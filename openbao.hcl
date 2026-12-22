listener "tcp" {
  address         = "0.0.0.0:8200"
  cluster_address = "0.0.0.0:8201"
  tls_disable     = true
}

storage "postgresql" {
  connection_url = "postgres://openbao:openbao@postgres:5432/openbao?sslmode=disable"
  ha_enabled     = "true"
  max_parallel             = "8"
  transaction_max_parallel = "7"
}
