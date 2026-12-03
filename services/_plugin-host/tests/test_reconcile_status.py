"""The reconcile status the fleet reads without a user token (biffo-template#2572)."""

from __future__ import annotations

import contextlib
import json
from pathlib import Path

import pytest
from biffo_plugin_sdk import reconcile as reconcile_module
from biffo_plugin_sdk import report_reconciled
from plugin_host.app import build_plugin_host
from plugin_host.mount import GateError
from starlette.applications import Starlette
from starlette.testclient import TestClient

SHA = "4724daac8a" + "0" * 30
REPO_ROOT = Path(__file__).resolve().parents[3]
# This package's sdist carries its tests without the repo around them.
requires_repo = pytest.mark.skipif(
    not (REPO_ROOT / "core-manifest.json").is_file(), reason="needs a repo checkout"
)


@pytest.fixture(autouse=True)
def _fresh_reports(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(reconcile_module, "_reported", set())


def _deny(token: str, required_group: str):
    raise GateError(401, "No bearer token.")


def _plugin(root: Path, *, declare: bool = True, sha: str | None = SHA, url: str = "") -> None:
    directory = root / "scout"
    directory.mkdir()
    manifest: dict = {
        "name": "scout",
        "version": "1.0.0",
        "user_ingress": {"required_group": "founder", "app": "scout.app:app"},
    }
    if declare:
        manifest["reconcile"] = {
            "status_url": url or "https://x.example/api/v1/plugins/scout/reconcile-status"
        }
    (directory / "biffo.plugin.json").write_text(json.dumps(manifest))
    if sha is not None:
        (directory / ".biffo-plugin-provenance.json").write_text(json.dumps({"sha": sha}))


def _app(*, reconciles: bool, then_crashes: bool = False) -> Starlette:
    @contextlib.asynccontextmanager
    async def lifespan(_app):
        if reconciles:
            report_reconciled()
        if then_crashes:
            raise RuntimeError("boom")
        yield

    return Starlette(lifespan=lifespan)


def _get(root: Path, app: Starlette, path: str = "/scout/reconcile-status"):
    host = build_plugin_host(str(root), authorize=_deny, load=lambda _ref: app)
    with TestClient(host) as client:
        return client.get(path)


def test_a_reconciled_plugin_reports_its_vendored_sha_without_a_token(tmp_path: Path) -> None:
    _plugin(tmp_path)
    response = _get(tmp_path, _app(reconciles=True))
    assert response.status_code == 200
    assert response.json() == {"sha": SHA}


def test_no_sha_until_the_plugin_reports(tmp_path: Path) -> None:
    _plugin(tmp_path)
    response = _get(tmp_path, _app(reconciles=False))
    assert response.status_code == 503
    assert "sha" not in response.json()


def test_a_failed_startup_reports_no_sha(tmp_path: Path) -> None:
    _plugin(tmp_path)
    response = _get(tmp_path, _app(reconciles=True, then_crashes=True))
    assert response.status_code == 503
    assert "sha" not in response.json()


def test_a_copy_with_no_recorded_sha_reports_none(tmp_path: Path) -> None:
    _plugin(tmp_path, sha=None)
    response = _get(tmp_path, _app(reconciles=True))
    assert response.status_code == 503
    assert "sha" not in response.json()


def test_every_other_plugin_path_stays_gated(tmp_path: Path) -> None:
    _plugin(tmp_path)
    assert _get(tmp_path, _app(reconciles=True), "/scout/sessions").status_code == 401


def test_without_a_declaration_the_path_stays_gated(tmp_path: Path) -> None:
    _plugin(tmp_path, declare=False)
    assert _get(tmp_path, _app(reconciles=True)).status_code == 401


def test_a_bad_status_url_costs_only_the_status_route(tmp_path: Path) -> None:
    _plugin(tmp_path, url="/relative")
    assert _get(tmp_path, _app(reconciles=True)).status_code == 401


@requires_repo
def test_the_gateway_lets_the_route_through_without_a_token() -> None:
    terraform = (REPO_ROOT / "infra/environments/dev/plugin-host.core.tf").read_text()
    block = terraform.split('resource "aws_apigatewayv2_route" "plugin_reconcile_status"')[1]
    block = block.split("\n}")[0]
    assert '"GET /api/v1/plugins/{name}/reconcile-status"' in block
    assert 'authorization_type = "NONE"' in block


@requires_repo
def test_every_host_packaging_step_ships_the_provenance_record() -> None:
    workflow = (REPO_ROOT / ".github/workflows/deploy-app.yml").read_text()
    manifests = workflow.count('cp "$manifest" "$pkg/services/$name/biffo.plugin.json"')
    records = workflow.count(
        'cp "$plugin_dir/.biffo-plugin-provenance.json" "$pkg/services/$name/"'
    )
    assert manifests > 0
    assert records == manifests
