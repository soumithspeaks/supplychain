# Supply Chain Security Pipeline

Build, scan, sign, and enforce. Only images that passed CI checks and carry a valid signature can run in the cluster.

## Agent instructions (read first)

- This file is the full spec. Do not add features, services, or files beyond it.
- Work one phase at a time. After each phase run its **Check** command, show me the output, and stop for my go-ahead.
- Keep command output short (use `| tail -20`). Do not paste large logs back.
- If a tool version or flag differs from this file, check the tool's `--help` or docs and tell me what changed.
- Replace `OWNER/REPO` with my GitHub `owner/repo` in lowercase everywhere.

## Flow

```
git push -> GitHub Actions: build -> Trivy scan (gate) -> push to GHCR
         -> Syft SBOM -> Cosign keyless sign + attest SBOM
         -> kind cluster + Kyverno: admit only images signed by this repo's workflow
```

Key idea: the signing step only runs if the scan passes, and Kyverno rejects unsigned images. So vulnerable or untrusted images cannot reach the cluster.

## Stack

| Concern | Tool |
|---|---|
| CI | GitHub Actions |
| Registry | GHCR (`ghcr.io`), package set to **public** to avoid pull secrets |
| SBOM | Syft (SPDX JSON) |
| Vulnerability scan | Trivy |
| Signing | Cosign keyless (GitHub OIDC, no keys to manage) |
| Cluster | kind (local) |
| Admission policy | Kyverno `verifyImages` |

Prereqs on my machine: docker, kind, kubectl, helm, cosign, git.

## Repo layout

```
.
├── app/                  # tiny Flask app: GET / returns "ok", GET /health
│   ├── app.py
│   ├── requirements.txt  # pinned versions
│   └── Dockerfile        # python:3.12-slim, non-root user, multi-stage not required
├── .github/workflows/pipeline.yml
├── k8s/
│   ├── kind-config.yaml  # single node cluster
│   ├── verify-policy.yaml
│   └── deployment.yaml   # uses image placeholder, deployed with kubectl
├── Makefile              # targets in Phase 5
└── README.md
```

## Phase 1: App and container

1. Create the Flask app and Dockerfile as above. Run as a non-root user. Pin all dependency versions.
2. Add `.dockerignore` (`.git`, `__pycache__`, `*.md`).

**Check:** `docker build -t app:test app/ && docker run --rm -p 8080:8080 app:test` then `curl localhost:8080/health` returns 200.

## Phase 2: CI pipeline

Create `.github/workflows/pipeline.yml`. Pin each action to a specific version tag. Behavior: on pull requests build and scan only; on push to `main` also push, generate SBOM, sign, and attest.

```yaml
name: pipeline
on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read
  packages: write
  id-token: write   # required for keyless signing

jobs:
  build-scan-sign:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Set lowercase image name
        run: echo "IMAGE=ghcr.io/${GITHUB_REPOSITORY,,}" >> "$GITHUB_ENV"

      - uses: docker/setup-buildx-action@v3

      - name: Build (local only)
        uses: docker/build-push-action@v6
        with:
          context: app
          load: true
          tags: ${{ env.IMAGE }}:${{ github.sha }}
          cache-from: type=gha
          cache-to: type=gha,mode=max

      - name: Trivy scan (fails on HIGH/CRITICAL)
        uses: aquasecurity/trivy-action@<pin-version>
        with:
          image-ref: ${{ env.IMAGE }}:${{ github.sha }}
          severity: HIGH,CRITICAL
          ignore-unfixed: true
          exit-code: "1"

      - name: Generate SBOM
        uses: anchore/sbom-action@<pin-version>
        with:
          image: ${{ env.IMAGE }}:${{ github.sha }}
          format: spdx-json
          output-file: sbom.spdx.json

      - name: Login to GHCR
        if: github.ref == 'refs/heads/main'
        uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Push
        if: github.ref == 'refs/heads/main'
        id: push
        uses: docker/build-push-action@v6
        with:
          context: app
          push: true
          tags: ${{ env.IMAGE }}:${{ github.sha }}
          cache-from: type=gha

      - uses: sigstore/cosign-installer@<pin-version>
        if: github.ref == 'refs/heads/main'

      - name: Sign and attest (by digest)
        if: github.ref == 'refs/heads/main'
        run: |
          cosign sign --yes "${IMAGE}@${{ steps.push.outputs.digest }}"
          cosign attest --yes --type spdxjson \
            --predicate sbom.spdx.json "${IMAGE}@${{ steps.push.outputs.digest }}"
```

Notes: always sign by digest, never by tag. After the first successful push, set the GHCR package visibility to public.

**Check:** push to `main`, workflow is green. Then locally:
```
cosign verify ghcr.io/OWNER/REPO:<sha> \
  --certificate-identity "https://github.com/OWNER/REPO/.github/workflows/pipeline.yml@refs/heads/main" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```
prints a verified signature.

## Phase 3: Cluster and Kyverno

```
kind create cluster --name sc --config k8s/kind-config.yaml
helm repo add kyverno https://kyverno.github.io/kyverno/
helm install kyverno kyverno/kyverno -n kyverno --create-namespace
kubectl -n kyverno rollout status deploy --timeout=180s
```

**Check:** `kubectl get pods -n kyverno` shows all Running.

## Phase 4: Admission policy

Create `k8s/verify-policy.yaml`:

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: verify-signed-images
spec:
  validationFailureAction: Enforce
  webhookTimeoutSeconds: 30
  rules:
    - name: verify-signature
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [default]
      verifyImages:
        - imageReferences:
            - "ghcr.io/OWNER/REPO*"
          mutateDigest: true
          verifyDigest: true
          required: true
          attestors:
            - entries:
                - keyless:
                    issuer: https://token.actions.githubusercontent.com
                    subject: https://github.com/OWNER/REPO/.github/workflows/pipeline.yml@refs/heads/main
                    rekor:
                      url: https://rekor.sigstore.dev
```

Apply it: `kubectl apply -f k8s/verify-policy.yaml`. If the installed Kyverno version rejects a field, check its `verifyImages` docs and adjust.

**Check:** `kubectl get cpol` shows the policy `READY: true`.

## Phase 5: Deploy and demo scenarios

`k8s/deployment.yaml` is a plain Deployment of the app in namespace `default`. Add a Makefile with: `cluster`, `kyverno`, `policy`, `deploy-good`, `deploy-bad`, `clean`.

Run three scenarios. These are the interview demo.

1. **Signed image is admitted.** `kubectl run good --image=ghcr.io/OWNER/REPO:<sha-from-ci>`. Pod starts. Run `kubectl get pod good -o jsonpath='{.spec.containers[0].image}'` to show Kyverno rewrote the tag to a digest.
2. **Unsigned image is blocked.** Build and push an image from the laptop (`docker push ghcr.io/OWNER/REPO:manual`), then `kubectl run bad --image=ghcr.io/OWNER/REPO:manual`. Expect a Kyverno denial mentioning signature verification. Save the error text.
3. **Vulnerable image never gets signed.** In a branch, set the Dockerfile base to an old image (for example `python:3.8` or an old pinned library). Open a PR. Trivy fails the job. Save a screenshot.

Bonus (only if scenarios 1 to 3 work): show the SBOM is attached with `cosign download attestation ghcr.io/OWNER/REPO@<digest> | head -c 500`.

**Check:** all three scenarios behave as described.

## Phase 6: Final README for the repo

Replace this file with a short project README containing: one architecture diagram (Mermaid is fine), the three demo results with screenshots, and a **Decisions** section answering:

- Why keyless signing over key pairs
- Why sign by digest, not tag
- Why Trivy gates before signing
- What this does NOT protect against (compromised dependency that has no CVE yet, malicious code in the repo itself, a compromised workflow)
- What I would add next (SLSA provenance, branch protection, Dependabot, policy for attestation contents)

## Definition of done

- [ ] Green workflow on `main` with a signed image and SBOM attestation
- [ ] Failed workflow on a PR with a known-vulnerable base image
- [ ] Kyverno admits the signed image and denies the manual one
- [ ] `make cluster kyverno policy` reproduces the setup from scratch
- [ ] Decisions section written in my own words

## Interview cheat sheet (for me, not the agent)

- **SBOM:** an inventory of components in the image. Lets you answer "are we affected?" when a new CVE drops.
- **Keyless signing:** a short-lived certificate is issued from the GitHub OIDC identity and logged in the Rekor transparency log. The signature proves which workflow built the image.
- **Why digest:** tags are mutable, digests are not.
- **Admission controller:** a webhook that approves or rejects objects before they are stored. Kyverno uses this to enforce the signature check.
- **Trivy limits:** only finds known CVEs, and `--ignore-unfixed` skips issues with no patch yet.
