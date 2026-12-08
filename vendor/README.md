# Vendored charts

Charts the umbrella (`codacy/`) installs from this folder instead of their upstream repository, because they need a fix
that can't be made through values. `codacy/requirements.yaml` points at each one with `file://../vendor/<chart>`; the
release pipeline's `helm dep build` packages them into the umbrella like any other dependency.

- **`rabbitmq`**: Bitnami's RabbitMQ chart 7.5.7 (archived upstream, so it no longer changes), unchanged except
  `charts/common/templates/_images.tpl`. Its `common.images.pullSecrets` printed `global.imagePullSecrets` entries
  written as `{name: <secret>}` (the form every Codacy chart needs) as `map[name:<secret>]`, so the broker's pod had
  no usable pull secret for the private `codacy/rabbitmq-sh` image. The fixed helper accepts both forms.
