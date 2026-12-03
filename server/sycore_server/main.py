"""SYCORE v1 API — six endpoints, zero cryptography.

    POST   /v1/identities                  publish public keys
    GET    /v1/identities/{user_id}        the trusted key directory
    POST   /v1/resources                   store a sealed envelope
    GET    /v1/resources/{resource_id}     fetch it, authorised by metadata
    GET    /v1/resources?project_id=…      list metadata (inbox)
    GET    /v1/audit                       what the operator did / was refused

The server decides *who may read a row* (owner, named in `wraps`, or a public
JAHR domain). It never decides *what the row means*: `ciphertext`, the wrap
blobs and the signature are opaque strings it stores and returns verbatim.

Authentication in this prototype is the `X-Sycore-User` header standing in for
a session token. That is a deliberate simplification, documented in
server/README.md — it is not part of the wire format.
"""

from __future__ import annotations

from typing import Any, Literal

from fastapi import FastAPI, Header, Path, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from .store import IDENTIFIER, Store, StoreError

DB_PATH = "sycore.db"
IDENTIFIER_PATTERN = r"^[A-Za-z0-9_-]{1,64}$"
MAX_BODY_BYTES = 8 * 1024 * 1024
IDENTIFIER_FIELDS = {
    "user_id", "project_id", "domain", "owner_id", "id", "to", "device_id",
    "resource_id",
}


def api_error(status: int, code: str) -> JSONResponse:
    """One error shape, and no caching of refusals or metadata."""
    return JSONResponse(
        status_code=status,
        content={"error": {"code": code}},
        headers={"cache-control": "no-store"},
    )

app = FastAPI(
    title="SYCORE v1",
    version="1.0.0",
    description="Blind storage: sealed boxes, recipient lists, signatures. No keys.",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

store = Store(DB_PATH)


# ── request size: count the bytes, not just the header ──────────
@app.middleware("http")
async def limit_body(request: Request, call_next):
    length = request.headers.get("content-length")
    if length is not None:
        if not length.isdigit() or int(length) > MAX_BODY_BYTES:
            return api_error(413, "payload_too_large")

    # `Content-Length` can be absent (chunked) or lie. Read the stream with a
    # hard cap, then hand the cached bytes to the router. This bounds the
    # memory a POST can make the process allocate.
    if request.method in {"POST", "PUT", "PATCH"}:
        total = 0
        chunks: list[bytes] = []
        try:
            async for chunk in request.stream():
                total += len(chunk)
                if total > MAX_BODY_BYTES:
                    return api_error(413, "payload_too_large")
                chunks.append(chunk)
        except Exception:
            return api_error(400, "bad_request")
        request._body = b"".join(chunks)  # noqa: SLF001 - Starlette's cache

    response = await call_next(request)
    response.headers["cache-control"] = "no-store"
    return response


# ── errors: one shape, no stack traces, no hints ─────────────────
@app.exception_handler(StoreError)
async def store_error_handler(_: Request, exc: StoreError) -> JSONResponse:
    return api_error(exc.status, exc.code)


@app.exception_handler(RequestValidationError)
async def validation_error_handler(
    _: Request, exc: RequestValidationError
) -> JSONResponse:
    # Pydantic validates the identifiers before the store does. Report the
    # SPEC §1 code rather than leaking field-by-field validation details.
    for error in exc.errors():
        loc = error.get("loc") or ()
        if (loc and str(loc[-1]) in IDENTIFIER_FIELDS
                and error.get("type") != "missing"):
            return api_error(422, "invalid_identifier")
    return api_error(422, "invalid_request")


class IdentityIn(BaseModel):
    user_id: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    dh_pub: str = Field(min_length=1, max_length=256)
    sign_pub: str = Field(min_length=1, max_length=256)


class WrapIn(BaseModel):
    to: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    kind: Literal["owner", "recipient"]
    epk: str = Field(min_length=1, max_length=128)
    nonce: str = Field(min_length=1, max_length=64)
    ct: str = Field(min_length=1, max_length=1024)


class EnvelopeIn(BaseModel):
    id: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    project_id: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    domain: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    owner_id: str = Field(min_length=1, max_length=64, pattern=IDENTIFIER_PATTERN)
    version: int = Field(ge=1)
    nonce: str = Field(default="", max_length=64)
    ciphertext: str = Field(default="", max_length=4_194_304)
    wraps: list[WrapIn] = Field(default_factory=list, max_length=512)
    signature: str | None = Field(default=None, max_length=256)
    alg: str = Field(default="A256GCM", max_length=32)


class PutIn(BaseModel):
    clearance: Literal["E2EE", "PLAIN", "JAHR"]
    envelope: EnvelopeIn


def actor_of(user: str | None) -> str:
    return (user or "").strip()


def require_actor(user: str | None) -> str:
    actor = actor_of(user)
    if not actor or not IDENTIFIER.fullmatch(actor):
        raise StoreError("unauthenticated", 401)
    return actor


# ── 1. identities ───────────────────────────────────────────────
@app.post("/v1/identities", status_code=201)
def create_identity(body: IdentityIn) -> dict[str, Any]:
    return store.put_identity(body.user_id, body.dh_pub, body.sign_pub)


# ── 2. the trusted directory ────────────────────────────────────
@app.get("/v1/identities/{user_id}")
def read_identity(user_id: str) -> dict[str, Any]:
    found = store.get_identity(user_id)
    if found is None:
        raise StoreError("not_found", 404)
    return found


# ── 3. store a sealed envelope ──────────────────────────────────
@app.post("/v1/resources", status_code=201)
def put_resource(
    body: PutIn,
    x_sycore_user: str | None = Header(default=None),
) -> dict[str, Any]:
    actor = require_actor(x_sycore_user)
    if actor != body.envelope.owner_id:
        raise StoreError("not_owner", 403)

    env = body.envelope.model_dump()
    return store.put_resource(
        project_id=env["project_id"],
        domain=env["domain"],
        clearance=body.clearance,
        envelope=env,
        actor=actor,
    )


# ── 5. list metadata (declared before /{id} so the path wins) ────
@app.get("/v1/resources")
def list_resources(
    project_id: str = Query(min_length=1, max_length=64,
                            pattern=IDENTIFIER_PATTERN),
    domain: str | None = Query(default=None, min_length=1, max_length=64,
                               pattern=IDENTIFIER_PATTERN),
    x_sycore_user: str | None = Header(default=None),
) -> dict[str, Any]:
    requester = actor_of(x_sycore_user)
    if requester:
        require_actor(requester)
    rows = store.list_resources(
        project_id=project_id,
        domain=domain,
        requester=requester,
    )
    return {
        "project_id": project_id,
        "domain": domain,
        "count": len(rows),
        "resources": rows,
        "policy": store.policy(project_id, domain) if domain else None,
    }


# ── 4. fetch one row ────────────────────────────────────────────
@app.get("/v1/resources/{resource_id}")
def get_resource(
    resource_id: str = Path(min_length=1, max_length=64,
                            pattern=IDENTIFIER_PATTERN),
    x_sycore_user: str | None = Header(default=None),
) -> dict[str, Any]:
    requester = actor_of(x_sycore_user)
    if requester:
        require_actor(requester)
    return store.get_resource(resource_id, requester=requester)


# ── 6. audit ────────────────────────────────────────────────────
@app.get("/v1/audit")
def audit(
    limit: int = Query(default=50, ge=1, le=500),
    x_sycore_user: str | None = Header(default=None),
) -> dict[str, Any]:
    require_actor(x_sycore_user)
    entries = store.audit_tail(limit)
    return {"count": len(entries), "entries": entries}


# ── health: not part of the API surface ─────────────────────────
@app.get("/health")
def health() -> dict[str, Any]:
    return {"ok": True, "wire": "v1", "crypto_lines": 0, "stats": store.stats()}
