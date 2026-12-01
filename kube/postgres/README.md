# Quick postgres deploy

## Bitnami helm chart

```bash
helm repo add bitnami https://charts.bitnami.com/bitnami
helm upgrade --install postgres bitnami/postgresql --version 18.12.31 -f values.yaml
```
