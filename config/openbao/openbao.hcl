# brainsOS: Segregated OpenBao Secret Manager Configuration (#387)
# Encrypted integrated Raft storage isolated from LiteLLM DB and Authentik Redis.

ui = true
disable_mlock = true
api_addr      = "https://127.0.0.1:8200"
cluster_addr  = "https://127.0.0.1:8201"

storage "raft" {
  path    = "/openbao/data"
  node_id = "brainsos-openbao-1"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_disable   = 0
  tls_cert_file = "/openbao/tls/openbao.crt"
  tls_key_file  = "/openbao/tls/openbao.key"
}
