# Multi-image example

A small app of three containers, used to demonstrate and self-test the `images` input of
`reusable-container-cicd.yml` (design: `docs/architecture/adr/0001-multi-image-pipeline.md`).

- `api` (port 8000): `GET /healthz`, `GET /api/hello`.
- `web` (port 8080): `GET /healthz`, and `GET /` which fetches the API server-side. The API URL is the build arg
  `API_INTERNAL_URL`, baked into the image at build time (a per-image build arg).
- `edge`: stock `nginxinc/nginx-unprivileged:1.27-alpine` with `edge/nginx.conf` mounted read-only. It is the only
  published port (`APP_PORT`, default 8080): `/api/` goes to `api`, everything else to `web`. The pipeline ships
  `edge/nginx.conf` to the host through `deploy_files`. The edge service carries the `deploy.files.sha` label so a changed
  config recreates it (see `deploy_files` in the root README), and `nginx.conf` re-resolves its upstreams through Docker's
  DNS (`resolver 127.0.0.11`) so a recreated `api` or `web` is found without restarting the edge.

Compose placeholders are `IMAGE_REF_API` and `IMAGE_REF_WEB`; both default to local tags so the stack starts without them.

## Run locally

```bash
docker compose -f examples/multi-image/compose.yml -f examples/multi-image/compose.dev.yml up -d --build --wait
curl -fsS http://127.0.0.1:8080/healthz
curl -fsS http://127.0.0.1:8080/api/hello
curl -fsS http://127.0.0.1:8080/
docker compose -f examples/multi-image/compose.yml -f examples/multi-image/compose.dev.yml down -v
```

Set `APP_PORT` if 8080 is taken. Run each image's unit tests with
`docker build --target test examples/multi-image/api` (and `.../web`).

## Pipeline wiring

`.github/workflows/self-test-multi.yml` calls the reusable workflow with:

```yaml
images: |
  [
    {"name": "api", "dockerfile": "examples/multi-image/api/Dockerfile", "context": "examples/multi-image/api",
     "test_target": "test", "target": "runtime"},
    {"name": "web", "dockerfile": "examples/multi-image/web/Dockerfile", "context": "examples/multi-image/web",
     "test_target": "test", "target": "runtime", "build_args": "API_INTERNAL_URL=http://api:8000",
     "platforms": "linux/amd64"}
  ]
compose_file: examples/multi-image/compose.yml
deploy_files: examples/multi-image/edge/nginx.conf
ci_env_file: examples/multi-image/ci.env
```

`ci.env` holds `APP_PORT=8080`, a stand-in for a non-secret value the compose file reads; see `ci_env_file` in the root README.
