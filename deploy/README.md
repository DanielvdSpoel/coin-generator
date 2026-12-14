# Deployment

Coin Designer runs on the UpCloud Kubernetes cluster described in
`../upcloud-cluster` (Traefik ingress, cert-manager with the `letsencrypt-dns01`
ClusterIssuer, Argo CD, the `ghcr-secret` pull secret in every namespace). Nothing
here installs cluster-wide components. Both namespaces, the preview wildcard
certificate and the Argo CD objects live in the cluster repo (`apps/coin-generator`).

**Prod is deployed by Argo CD** (upcloud-cluster `apps/coin-generator`, DAN-126):
it renders `deploy/prod` from `main` as release `coin-generator`. CI only builds
the images and commits their tag to `deploy/prod/values.yaml`; GitHub holds no
cluster credentials for prod. **Previews are deployed by Argo CD too**: the
ApplicationSet `coin-generator-preview` (pull-request generator) creates one
Application `coin-generator-pr-<n>` per open PR with the label `preview`, rendering
`deploy/preview` at the PR's head commit with images `sha-<head sha>`. GitHub holds
no cluster credentials at all.

| environment | namespace | host | release | trigger |
|---|---|---|---|---|
| preview | `coin-generator-preview` | `pr-<n>.coins.danielvdspoel.com` | `pr-<n>` | PR labelled `preview` → CI builds images → Argo CD; removed on close or unlabel |
| prod | `coin-generator` | `coins.danielvdspoel.com` | `coin-generator` | push to `main` → tag commit → Argo CD |

Both use the same umbrella chart shape: two `web-service` subcharts
(`oci://ghcr.io/danielvdspoel/charts/web-service`, aliases `backend` and `frontend`)
plus one Ingress that routes `/api` to the backend and `/` to the SPA. `preview/`
and `prod/` differ only in values.

TLS uses DNS-01 (`letsencrypt-dns01`), so both hosts may be proxied by Cloudflare
(orange cloud). Prod gets its own certificate per Ingress; previews share the
wildcard `*.coins.danielvdspoel.com` certificate (`coins-preview-wildcard`, in the
cluster repo's `apps/coin-generator/application.yml`), so a new PR has TLS immediately.
Traefik trusts Cloudflare's IP ranges for `X-Forwarded-For`, so per-IP rate limits
and access logs see the real visitor IP either way.

## One-time setup

Prerequisite in the cluster repo: the `letsencrypt-dns01` ClusterIssuer
(`infrastructure/cert-manager/README.md`) must be Ready, and both namespaces
must be in the Reflector allow-list of `infrastructure/ghcr-pull-secret`.

1. Cluster side: nothing to apply from here. The namespaces `coin-generator` and
   `coin-generator-preview` (with Pod Security labels), the wildcard Certificate
   `coins-preview-wildcard` (`*.coins.danielvdspoel.com` via DNS-01, Secret
   `coins-preview-wildcard-tls`; every preview Ingress points `tls.secretName` at
   it), the AppProjects, the Application and the preview ApplicationSet are in the
   cluster repo, `apps/coin-generator/`. Prod requests its own certificate through
   the Ingress annotation `cert-manager.io/cluster-issuer: letsencrypt-dns01`.
2. A repo label `preview`: `gh label create preview --description "Deploy a preview environment"`.
3. DNS in Cloudflare (zone `danielvdspoel.com`), done 2026-09-28. Certificates
   come from DNS-01, so the proxy never gets in the way of issuance; whether a
   record can be proxied depends only on Cloudflare's *edge* certificate.

   | type  | name      | content                                               | proxy  |
   |-------|-----------|-------------------------------------------------------|--------|
   | CNAME | `coins`   | `lb-0a5e0816152f4e54a879d0c06547b38f-1.upcloudlb.com` | orange |
   | CNAME | `*.coins` | `lb-0a5e0816152f4e54a879d0c06547b38f-1.upcloudlb.com` | grey   |

   `*.coins` stays **DNS-only (grey)**: Cloudflare's free Universal SSL covers
   `danielvdspoel.com` and `*.danielvdspoel.com` only, so a proxied
   `pr-12.coins.danielvdspoel.com` fails TLS at the edge before reaching Traefik.
   Grey sends previews straight to Traefik, which serves the wildcard certificate.
   Proxying previews would need Cloudflare Advanced Certificate Manager (paid);
   not worth it for ephemeral environments.

   SSL/TLS mode is **Full (strict)**. Traefik trusts Cloudflare's
   `X-Forwarded-For` (see the cluster repo's `infrastructure/traefik/README.md`),
   so rate limits and logs see real visitor IPs for the proxied prod host.
4. Repo variable `PREVIEW_DOMAIN=coins.danielvdspoel.com`.
5. Optional: a `ResourceQuota` in `coin-generator-preview` (in the cluster repo)
   so many open PRs cannot starve prod.
6. Observability, applied by a cluster admin:
   ```bash
   kubectl apply --server-side -f deploy/grafana/coin-generator-dashboard.yml
   ```
   The dashboard lands in Grafana's "Apps" folder. It is generated: edit
   `grafana/build_dashboard.py`, run it, commit both files. The
   `ServiceMonitor` and `PrometheusRule` ship with the prod chart. For Uptime
   Kuma, add a key to the `autokuma-monitors` ConfigMap in the cluster repo
   (`monitoring/uptime-kuma/autokuma-monitors-configmap.yml`):
   ```toml
   coin-generator.toml: |
     [http]
     name = "Coin Designer"
     url = "https://coins.danielvdspoel.com/api/health"
     parent_name = "cluster"
     expiry_notification = true
   ```

## Day to day

- Previews: add the label `preview` to a PR, **after reviewing its changes to
  `deploy/preview/`**: Argo CD renders that chart from the PR's own commit, and its
  project limits kinds and the namespace but not values (hosts, images,
  NetworkPolicy). The label means "I reviewed deploy/preview"; `.github/CODEOWNERS`
  makes that directory need the owner's review. `preview.yml` builds both images as
  `sha-<head sha>` and posts the URL; Argo CD picks the PR up within about
  5 minutes (app `coin-generator-pr-<n>`) and follows every push. Close the PR or
  remove the label and Argo deletes the preview. Pods in ImagePullBackOff right after
  a push are waiting for the build; they start by themselves.
- Prod: merge to `main`. `prod.yml` builds both images as `sha-<commit>` and
  commits that tag to `deploy/prod/values.yaml` on `main` (`deploy: prod
  sha-… [skip ci]`); Argo CD rolls it out within a few minutes. The bump is
  forward-only: a late run never overwrites a newer tag. Check the rollout in
  the Argo CD UI (app `coin-generator`) or with
  `kubectl -n coin-generator rollout status deploy/coin-generator-api`.
- Releases: `git tag v1.2.3 && git push --tags` builds images tagged `1.2.3`
  and `1.2` and creates a GitHub Release with generated notes. Deploys still
  come from `main`.
- Metrics: Grafana → Apps → Coin Designer (request rate, p95 per endpoint,
  build times, cache hit ratio, timeouts, refused requests, pod CPU/memory).
  Alerts (`CoinPreviewSlow`, `CoinApiErrors`, `CoinBuildTimeouts`,
  `CoinApiReplicasLow`) go through the cluster's Alertmanager.
- Logs: Loki, `{namespace="coin-generator", pod=~".*-api-.*"} | json`. Access
  lines for GLB and export requests carry `config_hash` (the GLB ETag) and
  `cache`; the dashboard's log panel filters by a hash prefix.
- Abuse controls, outermost first: Traefik `rateLimit` on `/api` (10 req/s,
  burst 20 per visitor), `buffering` (10 MB bodies), the backend's
  per-visitor caps (1 export, 3 previews in flight → 429) and contact limit
  (3 per 10 min), then the build timeout (20 s). The visitor is found in
  `X-Forwarded-For` by skipping Cloudflare's ranges (`TRUSTED_PROXIES` in
  `prod/values.yaml` and `apiMiddlewares.rateLimit.trustedProxies`; update both
  when Cloudflare publishes new ranges).
- Load test: `loadtest/README.md` (k6, 20 visitors dragging a slider).
- Rollback: revert the `deploy: prod sha-…` commit on `main` (or set both
  tags in `deploy/prod/values.yaml` to an older `sha-<commit>`); Argo CD rolls
  back. Never `helm upgrade`/`helm rollback` prod: Argo CD renders the chart
  itself, the Helm release history is stale.
- Local check of the charts: `make helm-lint`.
- Bumping the `web-service` chart: change `version` in both `Chart.yaml` files,
  run `helm dependency update deploy/preview deploy/prod`, commit the lock files.
- Certificates: `kubectl get certificate -A | grep coin` shows prod and the preview
  wildcard; cert-manager renews both. If the wildcard is ever deleted, Argo CD's
  root app recreates it from the cluster repo; running previews pick up the new
  Secret without a redeploy.
- A certificate that does not issue: `kubectl describe certificate -n <ns>`,
  then the `CertificateRequest`, `Order` and `Challenge` it points to
  (`kubectl get challenges -A`). DNS-01 failures are nearly always the
  Cloudflare API token (SealedSecret in the cluster repo's
  `infrastructure/cert-manager/`) or a stale `_acme-challenge` TXT record;
  delete the failed `Challenge` to retry. Let's Encrypt rate limits show in the
  `Order` status. Meanwhile Traefik serves its default certificate.

## Known gaps

- **Cluster CPU is nearly fully requested** (3 nodes × 2 vCPU, ~90 % of requests
  allocated by other apps on 2026-09-28). The charts use small CPU requests so
  pods schedule; phase 1+ builds will need either a fourth node or right-sizing
  the other apps' requests before raising ours.

- **No metrics-server on the cluster.** The prod backend runs a fixed 2 replicas;
  `hpa.enabled` stays false until metrics-server is installed from the cluster
  repo. The `CoinApiAtMaxReplicas` alert appears once it is enabled.
- **Egress is not restricted in prod.** The NetworkPolicies limit ingress to Traefik
  (and Prometheus for the API). Previews render no NetworkPolicy: the cluster repo
  fences `coin-generator-preview` instead (in only from Traefik, out only DNS and
  the public internet; upcloud-cluster `apps/coin-generator`, DAN-91). Pinning prod
  egress to DNS, the SMTP host and filamentcolors.xyz needs a CiliumNetworkPolicy
  with `toFQDNs`.
- **Frontend compression is gzip only**: the unprivileged nginx image has no
  brotli module, and Cloudflare re-compresses for browsers anyway.
- **Images must declare a numeric `USER`.** The chart sets `runAsNonRoot: true`,
  and Kubernetes rejects an image whose user is a name (`CreateContainerConfigError:
  image has non-numeric user`). Both Dockerfiles use numeric UIDs.

## Secrets

`coin-generator-smtp` in the prod namespace holds the SMTP settings for
"request a print" (D19): `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD`,
`SMTP_FROM`. The values live in OpenBao, one path per key:
`secret/coin-generator/prod/<KEY>` (field `value`). The ExternalSecret in
`deploy/prod/templates/externalsecret-smtp.yml` turns every key under that path into the
Secret (DAN-126; how it works: upcloud-cluster
`infrastructure/external-secrets/README.md`). Don't edit the Secret itself: ESO
overwrites it every 5 minutes.

The prod values read each key with `optional: true`, so a missing key means the
backend logs contact mails instead of sending them. Change a value in the vault UI
(vault.danielvdspoel.com, project coin-generator, `prod`) or with
`bao kv put secret/coin-generator/prod/<KEY> value=-`; ESO updates the Secret within
5 minutes, then restart the API (`kubectl rollout restart deploy/coin-generator-api
-n coin-generator`) or wait for the next deploy. Without any SMTP key the
ExternalSecret fails: set `smtpExternalSecret.enabled: false` in
`deploy/prod/values.yaml` to run without mail.

Previews never send mail: they have no SMTP settings, so the logging mailer
is used.
