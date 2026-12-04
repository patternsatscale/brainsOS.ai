# ==============================================================================
# brainsOS: Shared Dummy Compose Environment Helper for Offline Verification
#
# Regular file (mode 0644, zero symlinks per AGENTS.md Rule 8) compatible with
# both macOS Bash 3.2 and Ubuntu/DGX OS Bash 5.x.
#
# Why: `docker compose config` rejects empty required variables (`:?`) when `.env`
# does not exist on an unconfigured clone (Rule 13). Generating a temporary
# `--env-file` from `.env.example` lets CI and `--dry-run` validate Compose
# topology offline without ever mutating or creating a real `.env` on disk.
# ==============================================================================

[ -n "${_BRAINSOS_COMPOSE_ENV_LOADED:-}" ] && return 0
_BRAINSOS_COMPOSE_ENV_LOADED=1

TMP_COMPOSE_ENV="${TMP_COMPOSE_ENV:-}"
COMPOSE_ENV_ARGS=()

brainsos_prepare_compose_env_args() {
  local repo_root="${1:?brainsos_prepare_compose_env_args requires repo_root}"
  TMP_COMPOSE_ENV=""
  COMPOSE_ENV_ARGS=()

  if [ ! -f "${repo_root}/.env" ] && [ -f "${repo_root}/.env.example" ]; then
    TMP_COMPOSE_ENV="$(mktemp)"
    local _line _k _v
    while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
        ""|\#*) continue ;;
        *=*)
          _k="${_line%%=*}"
          _v="${_line#*=}"
          _k="${_k#"${_k%%[![:space:]]*}"}"
          _k="${_k%"${_k##*[![:space:]]}"}"
          if [ -z "${_v}" ]; then
            _v="verify-dummy-${_k}"
          fi
          printf '%s=%s\n' "${_k}" "${_v}" >> "${TMP_COMPOSE_ENV}"
          ;;
      esac
    done < "${repo_root}/.env.example"
    COMPOSE_ENV_ARGS=("--env-file" "${TMP_COMPOSE_ENV}")
  fi
}

brainsos_cleanup_compose_env() {
  if [ -n "${TMP_COMPOSE_ENV:-}" ] && [ -f "${TMP_COMPOSE_ENV}" ]; then
    rm -f "${TMP_COMPOSE_ENV}"
  fi
}
