# Seguridad local

Flux applies Pod Security Admission in `restricted` mode to `store-application` and `store-web` before reconciling their workloads. The API, worker, web, and catalog-init pods do not mount ServiceAccount tokens. Traefik rate-limits and requires Basic Auth for the public site and its same-origin API proxy. CI scans application images with Trivy; the release workflow signs the API and web image digests with Cosign keyless signing.

## Image signature verification

Flux installs Kyverno in its dedicated `kyverno` namespace and applies an `ImageValidatingPolicy` for the API and web images published under `ghcr.io/alexander-carvajal/distributedsystems`. The policy trusts only the `release.yml` GitHub Actions workflow on `main`, with the GitHub Actions OIDC issuer and Sigstore transparency log. Matching image tags are converted to digests.

The policy is enforced: `validationActions: Deny` and `failurePolicy: Fail`. It denies matching API/web Pods when Kyverno cannot verify their Cosign signature or resolve the registry. Flux makes the API and web Kustomizations depend on `store-image-verification`, so the verifier is Ready before those workloads reconcile.

The Release images workflow for main commit `5ec67fd22f1e47a0d620237c7546704fff708a49` completed successfully and published/signed both images. The development overlays deploy those immutable commit tags; Kyverno resolves them to digests during admission. A no-scheduler audit Pod confirmed that Kyverno processed both images and rewrote each tag to its digest without pulling or running them.

When advancing the images, update the API and web tags only after the Release images workflow succeeds and verify the signatures. From PowerShell, replace `<commit-sha>` with that release commit:

```powershell
$identity = 'https://github.com/Alexander-Carvajal/DistributedSystems/.github/workflows/release.yml@refs/heads/main'
$issuer = 'https://token.actions.githubusercontent.com'
cosign verify "ghcr.io/alexander-carvajal/distributedsystems/store-api:sha-<commit-sha>" `
  --certificate-identity $identity `
  --certificate-oidc-issuer $issuer
cosign verify "ghcr.io/alexander-carvajal/distributedsystems/store-web:sha-<commit-sha>" `
  --certificate-identity $identity `
  --certificate-oidc-issuer $issuer
```

The local CA and `store.localhost` certificate are issued by cert-manager. After the `store-web` namespace exists, create the login secret:

```powershell
.\scripts\setup-phase7-auth.ps1 -Username student
```

The script prompts for the password, hashes it with bcrypt using the local `httpd` container, and stores only the hash in Kubernetes. Open `https://store.localhost`. To trust the certificate in Windows, export only the CA certificate from the `store-local-root-ca` Secret in `cert-manager` and import that `.crt` into the current user's trusted root store. Do not export or distribute the CA private key.

## Secret encryption with SOPS and age

The development database, API, and queue credentials are encrypted with SOPS using the age recipient below. Flux decrypts them in-cluster before applying them. The private age key is stored locally at `.tools/sops/age/keys.txt` (ignored by Git) and in `flux-system/sops-age`; never commit or share that private key. Keep a protected backup because losing it makes these encrypted manifests unrecoverable.

```text
age14gjudzk2v9pga3ymyfl0aryvjzkmr2y6l096f3rgk3n8jdlss59q4srw8n
```

After recreating the cluster, install Flux and its `flux-system` namespace, then reinstall the key before relying on the encrypted resources:

```powershell
./scripts/setup-sops-age.ps1 -Kubeconfig "$env:USERPROFILE/.config/k3d/kubeconfig-distributed-lab.yaml"
```

The tracked SOPS files are under `deploy/overlays/dev/data/secrets/`, `deploy/overlays/dev/app-secrets/`, and `deploy/overlays/dev/catalog-init/`. To rotate a Kubernetes Secret, update it through the appropriate setup script, then use `scripts/encrypt-k8s-secret.ps1` to replace its tracked encrypted manifest. The script verifies decryption locally before writing ciphertext. CI skips Kubernetes Secret objects because their tracked `data` values and SOPS metadata are ciphertext; Flux decrypts them before API schema validation and apply.

Still outstanding in Phase 7: Wazuh and K3s audit-log forwarding. A kube-bench baseline report is available under `docs/security/`. Wazuh remains deferred until the laptop has sufficient free memory for the manager, indexer, dashboard, LGTM, and data services.
