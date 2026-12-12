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

- **Clones** count every `git clone` and `git fetch` of the repository: people, mirrors, bots, and this repository's own CI. Each CI run checks the repository out several times.
- **Views** are page views of the repository on github.com. They are not installations.
- **Unique cloners and visitors** are counted by GitHub per day, and again across its 14-day window. A daily unique count cannot be added up into a number of people: the same person or bot is counted again on each day.
  - Wherever the reports add daily unique counts, the row says "sum of daily unique ... (not unique people)".
  - GitHub's own 14-day unique count is kept as it was reported, in `data/traffic-window.csv`.
- **Release downloads** are GitHub's cumulative download counter for each release asset. One installation fetches several assets: the one-line installer downloads `get.ps1` and then a ZIP. Automated clients download assets too.
- **Workflow runs** are shown next to clones as context. They are not subtracted from clones: no clone is tagged with what made it, so the difference would not be a count of people either.
- **No number of users or installations is estimated anywhere.** wintelefluxana does not report home, so that number is unknown.

## How it works

The workflow runs daily at 04:37 UTC. You can also start it by hand (Actions > Traffic statistics > Run workflow). It runs only from the default branch, never for a pull request, and has two jobs.

1. **Collect** (read only) reads the API and saves one *observation* as a workflow artifact: everything it read, at one time, as JSON. The artifact holds no credential, URL or user name.
   - `TRAFFIC_READ_TOKEN` is used for the two traffic endpoints only.
   - The workflow's own token is used for everything else.
2. **Persist** (`contents: write`, with the workflow's own token):
   1. Checks out the collector from the same commit of the default branch.
   2. Fetches `traffic-stats` into an empty folder.
   3. Merges the observation, regenerates the reports, then commits and pushes only if something changed. It never force-pushes.

   If the push is rejected because the branch moved, it fetches again and merges again on top, up to 3 times.

Nothing from `traffic-stats` is ever executed: the merging code always comes from the default branch. Pushes made with the workflow's token start no workflow, so a statistics update can never start CI or a release.

### Merging rules

The merging is deterministic: the same data and the same observation always give the same files. Running the same observation twice changes nothing.

- **Traffic, per UTC day.** The newest observation of a day replaces older ones, even when its count is lower: GitHub revises recent days. Readings are never summed, and the maximum is not kept.
  - An observation processed late never replaces a newer one.
  - Days outside the newest 14-day window are kept as they were.
- **Missing is not zero.** A day that no observation covered has no row, and the charts show a gap. A zero is stored only when GitHub reported a zero for that day.
- **Provisional days.** Today and yesterday (UTC) are marked `provisional=1`. They are revised by later readings. Reports count completed days only.
- **Release downloads** are stored as a snapshot per observation and per asset ID, never per name. A replaced asset with the same name is a new asset.
  - Changes are computed between two snapshots of the same asset ID.
  - A counter that went down (asset deleted and re-uploaded) is left out, never counted as negative.
  - Downloads between two observations are reported over that interval. They are never spread over the days in between.
- **Workflow runs** are counted per UTC day and workflow over the last 14 days. Each observation replaces those 14 days as a whole, because runs can be deleted.
  - `data/workflow-coverage.csv` lists the days a complete listing covered: there, a day without runs had none.
  - If the listing was cut short (more than 1000 runs), nothing is changed.
- **Validation before writing.** Every observation is validated first: counts must be non-negative integers, unique counts no larger than totals, no future days, no conflicting duplicates. CSV columns must be the ones expected. A failure writes nothing, so the record is left as it was.
- **Escaping.** Text from the API (release tags, asset and workflow names) is escaped:
  - in Markdown, as plain text;
  - in SVG, as XML;
  - in CSV, as quoted text, with a leading `'` when it starts like a spreadsheet formula.

### Files on `traffic-stats`

All dates are UTC. Times are `YYYY-MM-DDTHH:MM:SSZ`. Counts are integers. An empty cell means not known.

| File | One row per | Columns |
|---|---|---|
| `data/traffic-daily.csv` | day | `date`, `clones`, `clones_uniques`, `views`, `views_uniques`, `provisional`, `observed_at` (the reading that set the row) |
| `data/traffic-window.csv` | observation and metric | `observed_at`, `metric` (`clones` or `views`), `first_date`, `last_date`, `count`, `uniques` (GitHub's 14-day totals) |
| `data/repository-daily.csv` | day (the last reading of the day) | `date`, `stars`, `forks`, `subscribers`, `open_issues` (pull requests not counted), `latest_release`, `latest_release_published`, `observed_at` |
| `data/release-downloads.csv` | observation and asset | `observed_at`, `release_id`, `release_tag`, `release_published`, `prerelease`, `asset_id`, `asset_name`, `asset_kind`, `download_count` (cumulative) |
| `data/workflow-daily.csv` | day and workflow | `date`, `workflow`, `runs`, `completed`, `succeeded`, `failed` (failure, timed out, startup failure), `cancelled`, `provisional`, `observed_at` |
| `data/workflow-coverage.csv` | day | `date`, `observed_at` |
| `data/metadata.json` | | schema version, collection start, latest observation, first, last and last final traffic day, missing days, a description of each file |

`asset_kind` is one of:

- `versioned-zip`
- `generic-zip`
- `bootstrap-script` (`get.ps1`)
- `checksum`
- `sbom`
- `other-zip`
- `other`

Draft releases are not recorded.

The files are plain CSV and JSON. A future statistics page on the project website could read them as they are from `https://raw.githubusercontent.com/<owner>/<repo>/traffic-stats/data/<file>`. It would need no API and no token, and the files are public whenever the repository is. A change of format raises `schema_version` in `metadata.json`.

## Setup (once, by the repository owner)

Until these steps are done, the scheduled run fails with "The TRAFFIC_READ_TOKEN secret is not set". To avoid that, do them before merging, or disable the workflow (see Operations).

1. **Create the token.** GitHub > Settings > Developer settings > Fine-grained tokens > Generate new token:
   - Resource owner: the repository's owner.
   - Repository access: *Only select repositories*, this repository only.
   - Repository permissions: **Administration: Read-only**. *Metadata: Read-only* is added automatically. Nothing else.
   - Expiration: up to a year. Note the date; see Rotating the token.

   The traffic endpoints need Administration read, which the workflow's own token cannot be given. That is the only reason for this token. It can read repository settings, but it cannot change anything or read code from a private repository.
2. **Store it as a secret** (repository Settings > Secrets and variables > Actions > New repository secret, named `TRAFFIC_READ_TOKEN`), or:

   ```text
   gh secret set TRAFFIC_READ_TOKEN --repo <owner>/<repo>
   ```

   (gh prompts for the value: it never appears in the shell history.)
3. **Create the branch.** Actions > Traffic statistics > Run workflow, tick *Create the traffic-stats branch*. The first run records everything GitHub still has: the last 14 days of traffic, current counters and download totals, and 14 days of workflow runs. Earlier traffic no longer exists anywhere and cannot be backfilled.
4. **Protect the branch** (recommended). Settings > Rules > Rulesets > New branch ruleset:
   - Target: `traffic-stats`.
   - Rules: *Restrict deletions*, *Block force pushes*.
   - Don't add *Require a pull request*: the workflow pushes directly.

   This does not change the existing ruleset for the default branch.

### Permissions

| Credential | Where | Permissions | Used for |
|---|---|---|---|
| `TRAFFIC_READ_TOKEN` (fine-grained, this repository only) | Collect job, one step | Administration: read, Metadata: read | `GET /repos/{repo}/traffic/clones`, `GET /repos/{repo}/traffic/views` only |
| Workflow token | Collect job | `contents: read`, `actions: read` | the repository, releases, workflow runs, issue search |
| Workflow token | Persist job | `contents: write` | fetching and pushing `traffic-stats` |

Both tokens stay out of:

- the files on the branch;
- the observation artifact;
- `.git/config` (git gets the token from a credential helper that reads the job's environment);
- command lines;
- the log. Error messages name the endpoint and the HTTP status, never a header.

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
- it is never executed;
- it is never released;
- it can be protected against force pushes and deletion.

So this setup uses the branch. A separate repository can be adopted later: copy `data/`, and point the persist job's remote at the new repository and its token. Ask before doing that; it is not set up here.

## Operations

| Task | How |
|---|---|
| Run now | Actions > Traffic statistics > Run workflow. Safe at any time: a repeat merge without new data makes no commit. |
| Local dry run (no writes to GitHub) | See [Local dry run](#local-dry-run). |
| See missing days | `python tools/traffic/traffic_stats.py status --data-dir <checkout of traffic-stats>`, or `missing_dates` in `data/metadata.json`. |
| Missed runs | Up to 13 missed days are filled by the next run: the 14-day window still holds them. Longer gaps stay gaps. A scheduled run can be skipped or delayed by GitHub at busy times; the daily schedule leaves margin. |
| Schedule disabled | GitHub disables scheduled workflows in a repository without activity for 60 days. Re-enable under Actions > Traffic statistics. Gaps up to 13 days are recovered by the next run. |
| Rotating the token | Create a new token as in Setup, overwrite the secret, then revoke the old token. An expired or revoked token fails the Collect job with "HTTP 401 ... rotate it". A token without Administration read fails with "HTTP 403 ... lacks the permission". |
| Recovering from a bad commit | On a checkout of `traffic-stats`, `git revert` the commit and push (no force push). The next run merges again on top. The observation of each run stays as an artifact for 7 days and can be merged again with `update`. |
| Repository renamed | The Collect job fails ("was the repository renamed?") rather than recording another repository. `$GITHUB_REPOSITORY` follows a rename on the next run. |
| Data format changed | `update` refuses CSV files whose columns differ from what it expects. A new format needs a migration step in the collector and a higher `schema_version`. |
| Disable, keeping the data | Actions > Traffic statistics > ... > Disable workflow (or `gh workflow disable traffic-stats.yml`). The branch and its data stay. Delete the secret too if it won't be re-enabled. |
| Add a chart annotation | Add `date,label` to `tools/traffic/events.csv` on the default branch. It shows from the next run on. |

### Local dry run

This reads the API with your own credentials and writes to a scratch folder. Nothing is pushed.

```text
# PowerShell; TRAFFIC_READ_TOKEN needs Administration read, as gh's own login has for an owner
$env:TRAFFIC_READ_TOKEN = gh auth token
$env:GITHUB_READ_TOKEN = gh auth token
python tools/traffic/traffic_stats.py collect --repo <owner>/<repo> --out $env:TEMP\observation.json
python tools/traffic/traffic_stats.py update --repo <owner>/<repo> --observation $env:TEMP\observation.json --data-dir $env:TEMP\traffic-dry-run --no-git-check
Remove-Item Env:TRAFFIC_READ_TOKEN, Env:GITHUB_READ_TOKEN
```

Without `--no-git-check`, `update` writes only into a checkout of the `traffic-stats` branch whose origin is the same repository on github.com.

### Tests

```text
python -m unittest discover -s tools/traffic -v
```

The tests use synthetic data and a fake HTTP transport: no network, no token. CI runs them in the *Traffic statistics tools* job.

### Exporting to InfluxDB or Grafana

The CSV files are the export format. For example, to load daily traffic into InfluxDB as line protocol:

```text
python -c "import csv,datetime as d;[print('github_traffic clones=%si,views=%si %d'%(r['clones'],r['views'],int(d.datetime.fromisoformat(r['date']+'T00:00:00+00:00').timestamp()))) for r in csv.DictReader(open('data/traffic-daily.csv')) if r['clones'] and r['views'] and r['provisional']=='0']" > traffic.lp
```

Then write `traffic.lp` with `influx write` (v2) or the `/write` endpoint (v1) at precision `s`. Grafana can also read the CSV files directly with a CSV data source plugin. Neither is set up by this repository.

## Limitations

- **Traffic before the first run is lost.** GitHub never returns more than the last 14 days.
- **Days and weeks are UTC.** GitHub's daily buckets start at midnight UTC, and weekly reports run Monday to Sunday UTC.
- **Release download counters** count requests for an asset, including retries, mirrors and automated checks. GitHub can reset a counter (asset re-uploaded); such resets are left out of changes.
- **Open issues** come from the search API, which can lag by a few minutes.
- **Workflow runs** are listed for 14 days, up to 1000 runs. Jobs within runs are not counted.
- **Each observation stores a snapshot of every release asset** (about 175 rows today). `release-downloads.csv` grows by that much per day, a few MB per year, which git compresses well.
