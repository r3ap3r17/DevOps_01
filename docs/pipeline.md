# Pipeline

GitHub Actions checks, builds, scans and publishes the three app services (`vote`, `result`, `worker`),
and cuts versioned releases with release-please. Deploying is a separate, manual workflow.
Redis and Postgres are stock images and are not built.

```
any push / PR to main / push to main
  ├─ static checks     actionlint
  ├─ hadolint ×3       Dockerfile lint, fails on errors
  └─ build ×3          install, compile, lint, import each service
        │  fail fast: no image is built until all of these pass
        │  branch pushes stop here
        ▼  (PRs and main)
     build-image ×3    buildx, per-service layer cache in the GitHub Actions cache
        │              image saved once and handed to every later job
        ▼
     scan-image ×3     Grype, fails on critical vulnerabilities that have a fix
        │
        ▼  (main only from here)
     publish ×3        push ghcr.io/<owner>/<repo>/<service>:sha-<commit>
        ▼
     release           release-please: update the release PR, or, when it was
                       just merged, create vX.Y.Z and tag the images with it

deploy (run by hand)   point stg or prod at a release tag or commit
```

## Files

| File | What it does |
|---|---|
| `.github/workflows/ci.yml` | The pipeline above |
| `.github/workflows/deploy.yml` | Points an environment at the images of a release tag or commit |
| `.github/release-please-config.json` | release-please settings: one version for the whole repo, tags `vX.Y.Z` |
| `.github/.release-please-manifest.json` | Current version. release-please updates it in each release PR |
| `CHANGELOG.md`, `version.txt` | Written by release-please on each release. Don't edit by hand |
| `.github/dependabot.yml` | Weekly PRs that bump pinned actions |
| `ci/deploy.sh` | Moves the environment tags, behind `deploy.yml` |
| `ci/release.sh` | Copies a commit's `sha-<commit>` images to its `vX.Y.Z` release tag |
| `ci/pin-actions.sh` | Rewrites `@vX.Y.Z` action pins to commit SHAs |

## One-time setup in GitHub

1. **Environments.** Settings > Environments: create `stg` and `prod`.
   On `prod`, turn on *Required reviewers* and add yourself.
   Optionally limit both to the `main` branch under *Deployment branches*.
2. **Protect main.** Settings > Rules > Rulesets, targeting `main`:
   require a pull request, require linear history, block force pushes,
   and require these status checks:
   `static checks`, `hadolint (vote)`, `hadolint (result)`, `hadolint (worker)`,
   `build (vote)`, `build (result)`, `build (worker)`,
   `build-image (vote)`, `build-image (result)`, `build-image (worker)`,
   `scan-image (vote)`, `scan-image (result)`, `scan-image (worker)`.
   The names must match the job names exactly, or PRs wait forever for a check that never runs.
3. **Short-lived branches.** Settings > General: turn on *Automatically delete head branches*
   and allow only squash merges, so the PR title becomes the commit message release-please reads.
4. **Give release-please a token.** PRs opened with the workflow's own token start no CI, so
   the release PR would wait forever for its required checks. Create a fine-grained personal
   access token (Settings > Developer settings > Fine-grained tokens): repository access *Only
   this repository*, permissions *Contents*, *Pull requests* and *Issues* set to *Read and
   write* (Issues is for the `autorelease:` labels). Save it as the repository secret
   `RELEASE_PLEASE_TOKEN` (Settings > Secrets and variables > Actions). The token expires,
   so set a reminder to renew it.
5. **Protect release tags.** Settings > Rules > Rulesets > New tag ruleset, target `v*`:
   *Restrict updates* and *Restrict deletions*. Leave creation allowed, release-please needs it.
6. **Pin new actions to SHAs.** When a workflow gets a new `uses: …@vX`, run and commit:
   ```
   bash ci/pin-actions.sh
   ```
   It fails if a version does not exist. Dependabot keeps existing pins current.

Packages appear in GHCR after the first push to main. They are linked to the repo by the
`org.opencontainers.image.source` label, so the workflow's own token can keep pushing to them.

## Tags

| Tag | Written by | Moves? |
|---|---|---|
| `sha-<full commit>` | `publish`, on every push to main | never. GHCR cannot lock tags, so `publish` refuses to push over an existing one |
| `vX.Y.Z` | `release`, when a release PR is merged | never. `release.sh` fails if it would point at other images |
| `stg`, `prod` | `deploy` | yes, it is what each environment runs |

All three services are rebuilt on every commit, so one commit, and so one release, always names a
complete, consistent set of images. Every tag of a commit has the same digest: nothing is rebuilt
after the scan.

## Releases

Versions come from commit messages ([Conventional Commits](https://www.conventionalcommits.org)).
With squash merges only the PR title counts.

| Commit / PR title | Bump |
|---|---|
| `fix: …` | patch, 0.1.0 → 0.1.1 |
| `feat: …` | minor, 0.1.0 → 0.2.0 |
| `feat!: …` or a `BREAKING CHANGE:` footer | major, 1.2.3 → 2.0.0 (before 1.0.0 only a minor bump) |
| `chore:`, `ci:`, `docs:`, `test:`, `refactor:` | no release |

1. On every push to main, the `release` job runs release-please. It opens or updates one PR,
   `chore(main): release X.Y.Z`, with the version bump and the `CHANGELOG.md` entry.
2. Merge that PR when you want a release. On the merge commit's CI run, release-please creates the
   `vX.Y.Z` git tag and GitHub Release. The same job then runs `ci/release.sh`, which copies that
   commit's images to `vX.Y.Z`.
3. Deploy with *deploy* and `vX.Y.Z` as the version.

Don't push `v*` tags by hand: release-please tracks the version in `.github/.release-please-manifest.json`
and fails if a tag it wants already exists. To force a version, put `Release-As: 2.0.0` in a
commit message body.

**The release PR runs CI like any other PR** because release-please opens it with
`RELEASE_PLEASE_TOKEN` (setup step 4). If its checks stay at *Expected — Waiting*, the secret is
missing or expired: release-please then fails with a 401. Renew the token, re-run the `release`
job, then close and reopen the existing PR to start its checks.

If image tagging fails (e.g. a registry hiccup), re-run the `release` job. `release.sh` skips
tags that already exist.

## Deploy

Run *deploy* from the Actions tab: pick `stg` or `prod` and give a release tag (`v1.2.3`) or a
commit SHA (short or full). Only commits whose CI run on main got through `publish` can be deployed.
`prod` waits for a reviewer.

Today "deploy" means moving the `stg` / `prod` tags in the registry. No cluster exists yet.
In the Kubernetes milestone only the *Promote* step in `deploy.yml` changes:
it will write image digests into the manifests Argo CD watches.

## Rollback

There is no separate rollback workflow. To go back, run *deploy* with the older release or commit.
Each deploy run is named `deploy <version> to <environment>`, so the Actions tab shows
what an environment ran before. `prod` rollbacks still wait for approval, like every `prod` deploy.

## Measuring the cache

Run *ci* from the Actions tab with **no_cache** ticked to get a cold build time.
Then run it again without it, or push a commit, to compare.

## Known gaps

- **Images are never started in CI.** The checks compile, lint and scan, but no job runs the
  containers. An image that crashes on startup is still published and can be released.
- **Nothing checks that actions are pinned.** Run `ci/pin-actions.sh` when adding one (setup step 6).
- **Nothing checks PR titles.** A PR without a Conventional Commits title produces no release.
- **Deploys queue.** Only one deploy per environment runs at a time. A newer deploy waiting for
  `prod` approval replaces an older one that was also waiting.
- **No canary or blue/green.** Argo Rollouts needs a cluster, so it waits for the Kubernetes milestone.
