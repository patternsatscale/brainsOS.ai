# brainsOS: Segregated OpenBao Secret Manager Configuration (#387)
# Encrypted integrated Raft storage isolated from LiteLLM DB and Authentik Redis.

ui = true
# Linux mlock() pins memory pages to avoid swap, but requires CAP_IPC_LOCK which our
# unprivileged container (`cap_drop: [ALL]`) intentionally omits; disk state is encrypted via Raft.
disable_mlock = true
api_addr      = "https://127.0.0.1:8200"
cluster_addr  = "https://127.0.0.1:8201"

# Embedded Raft storage keeps OpenBao self-contained with zero dependency on external DBs (Rule 6).
storage "raft" {
  path    = "/openbao/data"
  node_id = "brainsos-openbao-1"
}

# Mandatory internal TLS (`tls_disable = 0`) protects AppRole and OIDC tokens even inside Docker bridges.
listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_disable   = 0
  tls_cert_file = "/openbao/tls/openbao.crt"
  tls_key_file  = "/openbao/tls/openbao.key"
}
