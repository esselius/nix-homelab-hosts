# Host addressing inventory. The Taskfile resolves HOST to an address here so
# `task deploy HOST=rpi5-4gb` can never silently target the other board (the
# old independent HOST/IP defaults allowed exactly that).
{
  rpi5-8gb.ip = "192.168.50.80";
  rpi5-4gb.ip = "192.168.50.33";

  # Each host's SSH-key-derived age recipient (ssh-keyscan <ip> | ssh-to-age),
  # duplicated from the comments in .sops.yaml. The `sops-recipients` flake
  # check uses these to fail early when a host is missing from a creation rule
  # or its secrets file: otherwise the only symptom is a silent decryption
  # failure at boot (README "Known risks", sops).
  rpi5-8gb.age = "age1d8sutmfp9ew327lp5mnkncqa2y9dan4cfx80dxsdlsd2njzqzaus6wlr3e";
  rpi5-4gb.age = "age1q0kwlktcdcd8xzv7naz0k5t5d7u37pcue0xykr3xnrwq0mj9q9vqkn2clq";
}
