# Traffic statistics

GitHub keeps a repository's clone and view counts for 14 days. This tool keeps them for longer. Every day it records them on the `traffic-stats` branch, along with a few adoption indicators and some context:

- stars
- forks
- watchers
- open issues
- release asset download counters
- this repository's own workflow runs

It is a maintainer's tool. It is not part of wintelefluxana and isn't in the release package. Nothing here touches an installed copy of wintelefluxana. wintelefluxana itself does not phone home and has no telemetry.

| On the default branch (code) | On `traffic-stats` (data only) |
|---|---|
| `tools/traffic/traffic_stats.py`: the collector, standard-library Python 3.9 or later | `data/*.csv` and `data/metadata.json` |
| `tools/traffic/test_traffic_stats.py`: tests on synthetic data | `charts/*.svg` |
| `tools/traffic/events.csv`: dates to mark on the charts | `reports/weekly/<year>-W<week>.md` |
| `.github/workflows/traffic-stats.yml`: the daily run | `README.md`: the summary |

## What the numbers mean, and what they don't

- **Clones** are what GitHub's traffic API reports as clones. GitHub says it counts "full clones (not fetches)" and does not define them further.
  - They include anyone and anything that clones: people, mirrors and bots.
  - Most likely they also include this repository's own CI, since the counts rise and fall with CI activity. GitHub doesn't document that, so treat it as likely, not certain.
- **Views** are page views of the repository on github.com. They are not installations.
- **Unique cloners and visitors** are GitHub's own counts, which it doesn't define further. It gives one per day, and one across its 14-day window. A daily unique count cannot be added up into a number of people: the same person or bot is counted again on each day.
  - Wherever the reports add daily unique counts, the row says "sum of daily unique ... (not unique people)".
  - GitHub's own 14-day unique count is kept as it was reported, in `data/traffic-window.csv`.
- **Release downloads** are GitHub's cumulative download counter for each release asset.
  - One installation fetches several assets: the one-line installer downloads `get.ps1` and then a ZIP.
  - Automated clients download assets too.
  - The counters are read once a day, so a change is between two readings, not between two midnights.
- **Workflow runs** are shown next to clones as context. They are not subtracted from clones: no clone is tagged with what made it, so the difference would not be a count of people either.
- **No number of users or installations is estimated anywhere.** wintelefluxana does not report home, so that number is unknown.

All days are UTC: GitHub aligns its daily buckets to midnight UTC. GitHub updates clone and visitor figures hourly, so the current day is partial.

## How it works

The workflow runs daily at 04:37 UTC. You can also start it by hand (Actions > Traffic statistics > Run workflow). It runs only from the default branch, never for a pull request, and has two jobs.

1. **Collect** (read only, environment `traffic-collection`) reads the API and saves one *observation* as a workflow artifact: everything it read, at one time, as JSON. The artifact holds no credential, URL or user name.
   - `TRAFFIC_READ_TOKEN` is used for the two traffic endpoints only.
   - The workflow's own token is used for everything else.
   - Requests go to `https://api.github.com` only, and redirects are never followed, so the token cannot be forwarded anywhere else. A redirect, for example after a repository rename, is reported as an error.
2. **Persist** (`contents: write`, with the workflow's own token):
   1. Checks out the collector from the same commit of the default branch.
   2. Fetches `traffic-stats` into an empty folder.
   3. Merges the observation and regenerates the reports.
   4. Stages only the statistics files, then commits and pushes only if something changed. It never force-pushes.

   If the push is rejected because the branch moved, it fetches again and merges again on top, up to 3 times.

**The `traffic-stats` branch is treated as untrusted data.** Before reading anything, `update` checks the checkout, and refuses it (writing nothing) if it holds:

- a symbolic link or junction;
- an executable file;
- anything that is not a statistics file, such as a script, a workflow or any other file or folder.

It writes only the statistics files' own paths, inside the checkout and outside `.git`. Nothing from the branch is ever executed: the merging code always comes from the default branch.

**Statistics never cause a release.** Releases come from `release.yml`, which runs only on:

- a push to `master`;
- a CI run on `master`;
- a manual start.

Pushes made with the workflow's token start no workflow at all. The statistics workflow never changes `src/VERSION`, and nothing it does creates a release or a new version.

### Merging rules

The merging is deterministic: the same data and the same observation always give the same files. Running the same observation twice changes nothing.

- **Traffic, per UTC day and per metric.**
  - The newest observation of a day's clones (or views) replaces older ones, even when its count is lower: GitHub revises recent days.
  - Readings are never summed, and the maximum is not kept.
  - Each metric keeps its own `*_observed_at` and `*_provisional`. An observation processed late never replaces newer values, but it can fill a metric that is still missing for that day.
  - Days outside the newest 14-day window are kept as they were.
- **Missing is not zero.** A day that no observation covered has no value, and the charts show a gap. A zero is stored only when GitHub reported zero for that day. `metadata.json` lists the days without clone data and without view data separately.
- **Provisional days.** Today and yesterday (UTC) of each reading are provisional. They are revised by later readings. Reports and weekly comparisons count completed days only.
- **Release downloads** are stored as a snapshot per observation and per asset ID, never per name, with the asset's creation time. A replaced asset with the same name is a new asset. A change is computed between two observations, the *baseline* and the *end*:
  - **an asset in both:** the difference. A counter that went down is a reset, reported and left out, never counted as negative;
  - **an asset only at the end, created after the baseline:** counted from zero, because it was published in the period;
  - **an asset only at the end, created before the baseline:** unknown, reported and left out;
  - **an asset only at the baseline:** removed or replaced, reported and left out.

  The report names both observations. Downloads between them are never spread over the days in between. If either observation's release listing was cut short, the change is marked partial.
- **Workflow runs** are counted per UTC day and workflow over the last 14 days, one entry per run ID.
  - `data/workflow-coverage.csv` records, per day, the observation of a complete listing that covered it. There, a day without runs had none. A day is replaced only by an observation at least as new as the one that covered it, so a late older listing cannot bring back runs a newer one found absent.
  - A listing is complete only if it holds as many runs as the API says match. The listing stops at 1000 runs, possibly without a next page. An incomplete listing changes nothing.
  - Days that are uncovered or still provisional are missing, never zero.
- **Validation before writing.** Every observation is validated first:
  - counts are non-negative integers, with unique counts no larger than totals;
  - no future days, no conflicting duplicates, no repeated asset or run IDs;
  - no asset created after the observation.

  CSV columns must be the ones expected. A failure writes nothing, so the record is left as it was.
- **Escaping.** Text from the API (release tags, asset and workflow names) is escaped:
  - in Markdown, as plain text;
  - in SVG, as XML;
  - in CSV, as quoted text, with a leading `'` when it starts like a spreadsheet formula.

### Files on `traffic-stats`

All dates are UTC. Times are `YYYY-MM-DDTHH:MM:SSZ`. Counts are integers. An empty cell means not known.

| File | One row per | Columns |
|---|---|---|
| `data/traffic-daily.csv` | day | `date`; for `clones` and `views` each: the count, `*_uniques`, `*_provisional`, `*_observed_at` (the reading that set it) |
| `data/traffic-window.csv` | observation and metric | `observed_at`, `metric` (`clones` or `views`), `first_date`, `last_date`, `count`, `uniques` (GitHub's 14-day totals) |
| `data/repository-daily.csv` | day (the last reading of the day) | `date`, `stars`, `forks`, `subscribers`, `open_issues` (pull requests not counted), `latest_release`, `latest_release_published`, `observed_at` |
| `data/release-downloads.csv` | observation and asset | `observed_at`, `release_id`, `release_tag`, `release_published`, `prerelease`, `asset_id`, `asset_name`, `asset_kind`, `asset_created`, `download_count` (cumulative) |
| `data/workflow-daily.csv` | day and workflow | `date`, `workflow`, `runs`, `completed`, `succeeded`, `failed` (failure, timed out, startup failure), `cancelled`, `observed_at` |
| `data/workflow-coverage.csv` | day | `date`, `provisional`, `observed_at` |
| `data/observations.csv` | observation | `observed_at`, `releases`, `assets`, `releases_complete`, `workflow_runs`, `workflow_runs_total`, `workflow_runs_complete` |
| `data/metadata.json` | | schema version, collection start, latest observation, first, last and last final traffic day, missing clone and view days, a description of each file |

`asset_kind` is one of:

- `versioned-zip`
- `generic-zip`
- `bootstrap-script` (`get.ps1`)
- `checksum`
- `sbom`
- `other-zip`
- `other`

Draft releases are not recorded.

The files are plain CSV and JSON. A future statistics page on the project website could read them as they are from `https://raw.githubusercontent.com/<owner>/<repo>/traffic-stats/data/<file>`, with no API and no token. A change of format raises `schema_version` in `metadata.json`.

### What is public

In a public repository, all of this is public:

- the `traffic-stats` branch;
- the workflow's logs;
- its observation artifacts. Any signed-in GitHub user can download them for 7 days. They hold the same figures as the branch, plus the IDs, names, times and results of workflow runs, which the Actions tab already shows.

The traffic numbers GitHub otherwise shows only to people with push access therefore become public. Nothing else is added: no user names, no referrers, no paths, no credentials.

## Setup (once, by the repository owner)

Do these steps before merging, or the first scheduled run fails with "The TRAFFIC_READ_TOKEN secret of the traffic-collection environment is not set". **Create the environment before the workflow first runs.** GitHub creates a missing environment automatically, but without any branch restriction.

1. **Create the environment.** Settings > Environments > New environment, named `traffic-collection`:
   - Deployment branches and tags: *Selected branches and tags*, add `master` (the default branch) only.
   - Required reviewers: none. Collection is scheduled, and no one is there to approve it.
   - Wait timer: none.

   An environment secret is handed only to jobs that use the environment, and only on the branches the environment allows. A repository secret would be available to any workflow on any branch. The workflow also checks that it runs from the default branch.
2. **Create the token.** GitHub > Settings > Developer settings > Fine-grained tokens > Generate new token:
   - Resource owner: the repository's owner.
   - Repository access: *Only select repositories*, this repository only.
   - Repository permissions: **Administration: Read-only**. *Metadata: Read-only* is added automatically. Nothing else.
   - Expiration: 90 days is a reasonable balance. Note the date; see Rotating the token in Operations.

   GitHub requires push access to read traffic. For a fine-grained token, the permission that grants it is Administration: read, and the workflow's own token cannot be given that permission. That is the only reason for this token. It can read repository settings, but it cannot change anything, and it cannot read code from a private repository.
3. **Store the token in the environment.** Settings > Environments > `traffic-collection` > Environment secrets > Add secret, named `TRAFFIC_READ_TOKEN`. Or:

   ```text
   gh secret set TRAFFIC_READ_TOKEN --env traffic-collection --repo <owner>/<repo>
   ```

   (gh prompts for the value: it never appears in the shell history.) Don't create it as a repository secret.
4. **Merge, then create the branch.** Actions > Traffic statistics > Run workflow, tick *Create the traffic-stats branch*.

   The first run records everything GitHub still has at that moment:
   - the 14 days of traffic before the run;
   - current counters and download totals;
   - 14 days of workflow runs.

   Days that had already left GitHub's 14-day window before the first run cannot be backfilled. Every day still in the window at the first run is recorded.
5. **Protect the branch** (recommended). Settings > Rules > Rulesets > New branch ruleset:
   - Target: `traffic-stats`.
   - Rules: *Restrict deletions*, *Block force pushes*.
   - Don't add *Require a pull request*: the workflow pushes directly.

   This does not change the existing ruleset for the default branch.

Each run of the Collect job creates a deployment record for `traffic-collection` (shown under the repository's Deployments). That is how GitHub ties a job to an environment's branch rule. GitHub also offers `deployment: false` to skip the record, but its documentation doesn't say that branch restrictions still apply then, so it is not used.

### Permissions

| Credential | Where | Permissions | Used for |
|---|---|---|---|
| `TRAFFIC_READ_TOKEN` (fine-grained, this repository only; environment secret of `traffic-collection`, `master` only) | Collect job, one step | Administration: read, Metadata: read | `GET /repos/{repo}/traffic/clones`, `GET /repos/{repo}/traffic/views` only |
| Workflow token | Collect job | `contents: read`, `actions: read` | the repository, releases, workflow runs, issue search |
| Workflow token | Persist job | `contents: write` | fetching and pushing `traffic-stats` |

Both tokens stay out of:

- the files on the branch;
- the observation artifact;
- `.git/config` (git gets the token from a credential helper that reads the job's environment);
- command lines;
- the log. Error messages name the endpoint and the HTTP status, never a header or a redirect target.

No third-party action receives either token. The only actions used are GitHub's own checkout, upload-artifact and download-artifact, pinned to full commit SHAs.

### A separate private repository instead?

Keeping the data in a separate private repository would isolate it more strongly:

- the data would not be public;
- the write credential would have no access to the code.

It would also cost more:

- the token that writes there would have to be a second long-lived personal token with Contents: write, instead of the short-lived workflow token used now;
- the project website could not read the files without a token.

The traffic numbers GitHub shows owners are not sensitive for a public project, and the branch is isolated in the ways that matter:

- it shares no history with the code;
- it is validated as data and never executed;
- it is never released;
- it can be protected against force pushes and deletion.

So this setup uses the branch. A separate repository can be adopted later: copy `data/`, and point the persist job's remote at the new repository and its token. Ask before doing that; it is not set up here.

### A required status check?

The *Traffic statistics tools* CI job runs the tests on every pull request that changes code. It is also in the release's list of required CI jobs (`Get-ReleaseRequiredJob`), so a release cannot happen while it fails.

Adding it to the default branch ruleset's required checks would also block merging a PR that breaks it. That is recommended, and consistent with the other jobs: like them, it is skipped (and passes) for Markdown-only changes. It is not added here, because changing the live ruleset is the owner's decision.

## Operations

| Task | How |
|---|---|
| Run now | Actions > Traffic statistics > Run workflow. Safe at any time: a repeat merge without new data makes no commit. |
| Local dry run (no writes to GitHub) | See [Local dry run](#local-dry-run). |
| See missing days | `python tools/traffic/traffic_stats.py status --data-dir <checkout of traffic-stats>`, or `missing_clone_dates` and `missing_view_dates` in `data/metadata.json`. |
| Missed runs | Up to 13 missed days are filled by the next run: the 14-day window still holds them. Longer gaps stay gaps. A scheduled run can be skipped or delayed by GitHub at busy times; the daily schedule leaves margin. |
| Schedule disabled | GitHub disables scheduled workflows in a repository without activity for 60 days. Re-enable under Actions > Traffic statistics. Gaps up to 13 days are recovered by the next run. |
| Rotating the token | Create a new token as in Setup, overwrite the environment secret, then revoke the old token. Set a reminder for a week before expiry. An expired or revoked token fails the Collect job with "HTTP 401 ... rotate it". A token without Administration read fails with "HTTP 403 ... lacks the permission". |
| Recovering from a bad commit | On a checkout of `traffic-stats`, `git revert` the commit and push (no force push). The next run merges again on top. The observation of each run stays as an artifact for 7 days and can be merged again with `update`. |
| The run refuses the branch | Something other than statistics files is on `traffic-stats` (the error names it). Find out how it got there, then remove it with a normal commit. |
| Repository renamed | The Collect job fails ("was the repository renamed?", or a refused redirect) rather than recording another repository. `$GITHUB_REPOSITORY` follows a rename on the next run. |
| Data format changed | `update` refuses CSV files whose columns differ from what it expects. A new format needs a migration step in the collector and a higher `schema_version`. |
| Disable, keeping the data | Actions > Traffic statistics > ... > Disable workflow (or `gh workflow disable traffic-stats.yml`). The branch and its data stay. Delete the environment secret too if it won't be re-enabled. |
| Add a chart annotation | Add `date,label` to `tools/traffic/events.csv` on the default branch. It shows from the next run on. |

### Local dry run

This reads the API with your own credentials and writes to a scratch folder. Nothing is pushed.

```text
# PowerShell; reading traffic needs push access, which gh's own login has for an owner
$env:TRAFFIC_READ_TOKEN = gh auth token
$env:GITHUB_READ_TOKEN = gh auth token
python tools/traffic/traffic_stats.py collect --repo <owner>/<repo> --out $env:TEMP\observation.json
python tools/traffic/traffic_stats.py update --repo <owner>/<repo> --observation $env:TEMP\observation.json --data-dir $env:TEMP\traffic-dry-run --no-git-check
Remove-Item Env:TRAFFIC_READ_TOKEN, Env:GITHUB_READ_TOKEN
```

Without `--no-git-check`, `update` writes only into the top folder of a checkout of the `traffic-stats` branch whose origin is the same repository on github.com.

### Tests

```text
python -m unittest discover -s tools/traffic -v
```

The tests use synthetic data, a fake HTTP transport and, for redirects, a local loopback server: no token, no access to GitHub. CI runs them in the *Traffic statistics tools* job. The tests for symbolic links skip where links cannot be created, and the test for the executable bit skips on Windows; on CI (Linux) they all run.

### Exporting to InfluxDB or Grafana

The CSV files are the export format. For example, to load daily traffic into InfluxDB as line protocol:

```text
python -c "import csv,datetime as d;[print('github_traffic clones=%si,views=%si %d'%(r['clones'],r['views'],int(d.datetime.fromisoformat(r['date']+'T00:00:00+00:00').timestamp()))) for r in csv.DictReader(open('data/traffic-daily.csv')) if r['clones'] and r['views'] and r['clones_provisional']=='0' and r['views_provisional']=='0']" > traffic.lp
```

Then write `traffic.lp` with `influx write` (v2) or the `/write` endpoint (v1) at precision `s`. Grafana can also read the CSV files directly with a CSV data source plugin. Neither is set up by this repository.

## Limitations

- **Traffic is recorded from the first run's 14-day window on.** Days that had already left that window are gone for good.
- **Release download counters** count requests for an asset, including retries, mirrors and automated checks. GitHub can reset a counter (asset re-uploaded); such resets are left out of changes.
  - The change for an asset that existed before the first observation can't be known until it has two readings.
  - Weekly figures run between two daily readings (about 04:37 UTC), not from midnight to midnight.
- **Open issues** come from the search API, which can lag by a few minutes.
- **Workflow runs** are listed for 14 days, up to 1000 runs; a busier fortnight is not recorded. Jobs within runs are not counted.
- **Each observation stores a snapshot of every release asset** (about 175 rows today). `release-downloads.csv` grows by that much per day, a few MB per year, which git compresses well.
- **The Collect job creates a deployment record** for its environment on every run.
