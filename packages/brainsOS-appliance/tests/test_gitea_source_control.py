"""Unit and integration tests for Ticket #340 (Gitea Source Control & VS Code SCM) and Ticket #334 (Hermes WebUI routing)."""

import os
import shutil
import subprocess
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[3]
COMPOSE_APPS = REPO_ROOT / "docker" / "compose" / "compose.apps.yml"
COMPOSE_APPLIANCE = REPO_ROOT / "docker" / "compose" / "compose.appliance.yml"
COMPOSE_AGENTS = REPO_ROOT / "docker" / "compose" / "compose.agents.yml"
CADDYFILE = REPO_ROOT / "config" / "caddy" / "Caddyfile"
CADDYFILE_APPLIANCE = REPO_ROOT / "config" / "caddy" / "Caddyfile.appliance"
SETUP_GIT = REPO_ROOT / "scripts" / "setup" / "setup-git.sh"
EDITOR_ENTRYPOINT = REPO_ROOT / "docker" / "editor" / "entrypoint.sh"


def test_compose_apps_defines_gitea_service():
    """Verify compose.apps.yml defines the containerized Gitea service with Authentik SSO headers."""
    data = yaml.safe_load(COMPOSE_APPS.read_text(encoding="utf-8"))
    services = data.get("services", {})
    assert "gitea" in services, "gitea service must be defined in compose.apps.yml"

    gitea = services["gitea"]
    assert gitea["image"] == "gitea/gitea:1.22"
    assert gitea["container_name"] == "brainsos-app-git"
    assert "no-new-privileges:true" in gitea.get("security_opt", [])
    assert "127.0.0.1:${GITEA_HTTP_PORT:-3002}:3000" in gitea.get("ports", [])

    networks = gitea.get("networks", {})
    assert "brainsos-ingress-net" in networks
    assert "brainsos-ide-net" in networks
    # Hardened (#387): Gitea is isolated from brainsos-internal-net (agent plane)
    assert "brainsos-internal-net" not in networks
    aliases = networks["brainsos-ide-net"].get("aliases", [])
    for expected_alias in ("gitea", "git", "brainsos-git", "brainsos-app-git"):
        assert expected_alias in aliases

    env_list = gitea.get("environment", [])
    env_joined = "\n".join(env_list) if isinstance(env_list, list) else str(env_list)
    assert "GITEA__database__DB_TYPE=sqlite3" in env_joined
    assert "GITEA__server__ROOT_URL=https://${BRAINSOS_URL:-${BRAINSOS_DOMAIN:-local.brainsos.ai}}/git/" in env_joined
    assert "GITEA__security__REVERSE_PROXY_AUTHENTICATION_USER=X-Authentik-Username" in env_joined
    assert "GITEA__security__REVERSE_PROXY_AUTHENTICATION_EMAIL=X-Authentik-Email" in env_joined
    assert "GITEA__security__REVERSE_PROXY_AUTHENTICATION_FULL_NAME=X-Authentik-Name" in env_joined
    assert "GITEA__service__ENABLE_REVERSE_PROXY_AUTHENTICATION=true" in env_joined
    assert "GITEA__service__ENABLE_REVERSE_PROXY_AUTO_REGISTRATION=true" in env_joined
    assert "GITEA__ui__DEFAULT_THEME=gitea-dark" in env_joined
    assert "GITEA__security__SECRET_KEY=${GITEA_SECRET_KEY:-}" in env_joined
    assert "GITEA__security__INTERNAL_TOKEN=${GITEA_INTERNAL_TOKEN:-}" in env_joined
    assert "brainsos_gitea_secret_key" not in env_joined
    assert "brainsos_gitea_internal_token" not in env_joined
    assert "172.16.0.0/12" not in env_joined
    assert "10.0.0.0/8" not in env_joined
    assert "127.0.0.0/8" not in env_joined
    assert "GITEA__security__REVERSE_PROXY_TRUSTED_PROXIES=${CADDY_TRUSTED_PROXIES:-172.28.0.10/32,172.28.6.10/32}" in env_joined


def test_compose_appliance_resets_gitea_ports():
    """Verify compose.appliance.yml resets gitea host ports to enforce Single-Origin Port 443."""
    raw = COMPOSE_APPLIANCE.read_text(encoding="utf-8")
    assert "gitea:\n    ports: !reset []" in raw


def test_compose_agents_hermes_webui_and_search_keys():
    """Verify compose.agents.yml binds Hermes dashboard to 0.0.0.0, detaches ingress-net, and forwards web search API keys (#334 / #399)."""
    data = yaml.safe_load(COMPOSE_AGENTS.read_text(encoding="utf-8"))
    hermes = data["services"]["runner-hermes"]
    assert "brainsos-ingress-net" not in hermes.get("networks", {})
    env_joined = "\n".join(hermes.get("environment", []))

    assert "HERMES_DASHBOARD_HOST=0.0.0.0" in env_joined
    assert "HERMES_DASHBOARD_PORT=9119" in env_joined
    # Hardened (#387): runner receives non-secret OpenBao placeholder; real keys stay in OpenBao KV v2
    for key_var in ("FIRECRAWL_API_KEY", "TAVILY_API_KEY", "EXA_API_KEY", "BRAVE_SEARCH_API_KEY"):
        assert f"{key_var}=${{{key_var}:+in-transit-openbao-managed}}" in env_joined


def test_caddyfiles_route_git_and_hermes_runner():
    """Verify both Caddyfile and Caddyfile.appliance route /git/* to gitea:3000 and /runner* to runner-hermes:9119."""
    for caddy_path in (CADDYFILE, CADDYFILE_APPLIANCE):
        content = caddy_path.read_text(encoding="utf-8")
        assert "@git_no_slash path /git" in content, f"Missing @git_no_slash in {caddy_path}"
        assert "redir @git_no_slash /git/ 308" in content, f"Missing /git/ redirect in {caddy_path}"
        assert "handle /git/*" in content, f"Missing handle /git/* in {caddy_path}"
        assert "uri strip_prefix /git" in content, f"Missing uri strip_prefix /git in {caddy_path}"
        assert "reverse_proxy gitea:3000" in content, f"Missing reverse_proxy gitea:3000 in {caddy_path}"
        assert "header_up X-Authentik-Username {header.X-Authentik-Username}" in content
        assert "header_up X-Authentik-Email {header.X-Authentik-Email}" in content
        assert "header_up X-Authentik-Name {header.X-Authentik-Name}" in content
        assert "reverse_proxy runner-hermes:9119" in content, f"Missing runner-hermes:9119 in {caddy_path}"
        assert "header_up X-Forwarded-Prefix /runner" in content, f"Missing X-Forwarded-Prefix /runner in {caddy_path}"
        assert "runner-hermes:8787" not in content, f"Stale runner-hermes:8787 found in {caddy_path}"
        assert "(system_api_auth_true)" in content
        assert "path /api/v1/system/jobs-active /api/v1/system/health /api/v1/system/identity /api/v1/system/csrf" in content
        assert "@system_public_status" in content
        assert "(authentik_admin_forward_auth)" in content
        assert "header_up X-Authentik-Email {header.X-Authentik-Email}" in content


def test_setup_git_syntax_and_dry_run(tmp_path: Path):
    """Verify setup-git.sh passes bash -n and supports --dry-run."""
    syntax = subprocess.run(
        ["bash", "-n", str(SETUP_GIT)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert syntax.returncode == 0, syntax.stderr

    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    fake_docker = fake_bin / "docker"
    fake_docker.write_text("#!/usr/bin/env bash\nexit 1\n", encoding="utf-8")
    fake_docker.chmod(0o755)
    fake_home = tmp_path / "home"
    fake_home.mkdir()

    env_file = tmp_path / ".env"
    env_file.write_text(
        'BRAINSOS_URL="ec2-1-2-3-4.compute-1.amazonaws.com"\n'
        'BRAINSOS_LOCAL_DOMAIN="ops.brainsos.ai"\n'
        'BRAINSOS_SUPERUSER_USERNAME="jsm"\n',
        encoding="utf-8",
    )
    env = {
        k: v
        for k, v in os.environ.items()
        if not (k.startswith("BRAINSOS_") and k.endswith("_DIR"))
    }
    env.update(
        {
            "HOME": str(fake_home),
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
            "BRAINSOS_ENV_FILE": str(env_file),
            "BRAINSOS_DATA_DIR": str(tmp_path / "data"),
        }
    )
    proc = subprocess.run(
        [str(SETUP_GIT), "--dry-run"],
        capture_output=True,
        text=True,
        check=False,
        env=env,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert "GITEA_ROOT_URL=https://ec2-1-2-3-4.compute-1.amazonaws.com/git/" in proc.stdout
    assert "GITEA_PRIMARY_USER=jsm" in proc.stdout
    assert "GIT_REMOTE_URL=http://gitea:3000/jsm/agent-box.git" in proc.stdout


def test_setup_git_seed_only_initializes_repo_and_gitignore(tmp_path: Path):
    """Verify setup-git.sh --seed-only initializes /data as a main-branch Git repo with strict .gitignore."""
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    docker_log = tmp_path / "docker.log"
    fake_docker = fake_bin / "docker"
    fake_docker.write_text(
        f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{docker_log}"\nexit 1\n',
        encoding="utf-8",
    )
    fake_docker.chmod(0o755)
    fake_home = tmp_path / "home"
    fake_home.mkdir()

    data_dir = tmp_path / "data"
    (data_dir / "souls").mkdir(parents=True)
    (data_dir / "souls" / "bawtford.md").write_text("# Bawtford Soul\n", encoding="utf-8")
    (data_dir / "control_plane").mkdir(parents=True)
    (data_dir / "control_plane" / "secret.db").write_text("sqlite-bytes", encoding="utf-8")

    env_file = tmp_path / ".env"
    env_file.write_text(
        'BRAINSOS_SUPERUSER_USERNAME="operator"\n'
        'BRAINSOS_SUPERUSER_NAME="Operator User"\n'
        'BRAINSOS_LOCAL_DOMAIN="local.brainsos.ai"\n',
        encoding="utf-8",
    )
    env = {
        k: v
        for k, v in os.environ.items()
        if not (k.startswith("BRAINSOS_") and k.endswith("_DIR"))
    }
    env.update(
        {
            "HOME": str(fake_home),
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
            "BRAINSOS_ENV_FILE": str(env_file),
            "BRAINSOS_DATA_DIR": str(data_dir),
        }
    )
    proc = subprocess.run(
        [str(SETUP_GIT), "--seed-only"],
        capture_output=True,
        text=True,
        check=False,
        env=env,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert not docker_log.exists(), f"--seed-only must not invoke docker, got: {docker_log.read_text()}"
    assert (data_dir / "git").is_dir()
    assert (data_dir / ".gitignore").is_file()
    assert (data_dir / ".git").is_dir()

    branch = subprocess.run(
        ["git", "-C", str(data_dir), "branch", "--show-current"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    assert branch == "main"

    branches = subprocess.run(
        ["git", "-C", str(data_dir), "branch", "-a"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    assert "initial-setup" in branches
    assert "remotes/origin/main" in branches
    assert "remotes/origin/initial-setup" in branches

    upstream = subprocess.run(
        ["git", "-C", str(data_dir), "config", "--get", "branch.main.remote"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    assert upstream == "origin"

    tracked = subprocess.run(
        ["git", "-C", str(data_dir), "ls-files"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.splitlines()
    assert "souls/bawtford.md" in tracked
    assert "README.md" in tracked
    assert "control_plane/secret.db" not in tracked


def test_setup_git_fails_loudly_when_repo_creation_fails(tmp_path: Path):
    """Verify setup-git.sh uses BASIC_B64 (not write:repository PAT) for repo creation and fails non-zero on error."""
    content = SETUP_GIT.read_text(encoding="utf-8")
    assert 'GITEA_BASIC_B64="${BASIC_B64}"' in content
    assert 'Authorization: token %s' not in content.split("# 5. Create Default Repository")[1].split("# Push main")[0]

    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    real_git = shutil.which("git")
    assert real_git is not None
    fake_docker = fake_bin / "docker"
    fake_docker.write_text(
        """#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = "inspect" ]; then
  echo "true"; exit 0
fi
if [ "$1" = "exec" ]; then
  cmd_str="$*"
  if [[ "${cmd_str}" == *"gitea admin user list"* ]]; then exit 0; fi
  if [[ "${cmd_str}" == *"gitea admin user generate-access-token"* ]]; then echo "tok-test"; exit 0; fi
  if [[ "${cmd_str}" == *"healthz"* ]]; then exit 0; fi
  if [[ "${cmd_str}" == *"/user/repos"* ]]; then
    echo 'POST /api/v1/user/repos returned HTTP 403: {"message":"forbidden"}' >&2
    exit 1
  fi
fi
exit 0
""",
        encoding="utf-8",
    )
    fake_docker.chmod(0o755)
    fake_git = fake_bin / "git"
    fake_git.write_text(f'#!/usr/bin/env bash\nexec "{real_git}" "$@"\n', encoding="utf-8")
    fake_git.chmod(0o755)

    fake_home = tmp_path / "home"
    fake_home.mkdir()
    env_file = tmp_path / ".env"
    env_file.write_text(
        'BRAINSOS_SUPERUSER_USERNAME="jsm"\nBRAINSOS_ADMIN_PASSWORD="secret-pass"\nBRAINSOS_DOMAIN="box.example.test"\n',
        encoding="utf-8",
    )
    env = {k: v for k, v in os.environ.items() if not (k.startswith("BRAINSOS_") and k.endswith("_DIR"))}
    env.update(
        {
            "HOME": str(fake_home),
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
            "BRAINSOS_ENV_FILE": str(env_file),
            "BRAINSOS_DATA_DIR": str(tmp_path / "data"),
        }
    )
    proc = subprocess.run([str(SETUP_GIT)], capture_output=True, text=True, check=False, env=env)
    assert proc.returncode != 0
    assert "Failed to ensure Gitea repository" in proc.stderr
    assert "secret-pass" not in proc.stdout + proc.stderr


def test_editor_entrypoint_configures_git_and_scm():
    """Verify docker/editor/entrypoint.sh enables VS Code Git SCM and safe.directory /data."""
    syntax = subprocess.run(
        ["bash", "-n", str(EDITOR_ENTRYPOINT)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert syntax.returncode == 0, syntax.stderr

    content = EDITOR_ENTRYPOINT.read_text(encoding="utf-8")
    assert 'd["github.gitAuthentication"] = False' in content
    assert 'd["git.terminalAuthentication"] = False' in content
    assert 'd["git.enabled"] = True' in content
    assert 'd["git.path"] = "/usr/bin/git"' in content
    assert 'd["git.autofetch"] = True' in content
    assert 'd["git.confirmSync"] = False' in content
    assert 'd["git.enableSmartCommit"] = True' in content
    assert 'd["scm.alwaysShowRepositories"] = True' in content
    assert "git config --global --add safe.directory /data" in content
    assert "git config --global init.defaultBranch main" in content
    assert 'git config --global credential.helper "store --file=/data/.git/credentials"' in content
