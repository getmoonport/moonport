# Overnight storage recovery

From the docs workspace, run the offline example:

```sh
python3 -IB MacDashboard/tools/perf/night_cleanup.py --demo
```

The demo starts with 10 GB free. Its five synthetic proposals total 5 GB of
logical payload. It shows 16 GB free at 150 and 180 seconds, a 6 GB observed
increase, and zero bytes reclaimed by the program. A completed request is
skipped, an interrupted request is held, and one pending request progresses
after capacity stabilizes. The demo uses decimal GB.

To preview pressure on a destination, supply its directory, a label, and an
absolute cutoff in epoch seconds:

```sh
python3 -IB MacDashboard/tools/perf/night_cleanup.py simulate \
  --path /absolute/destination --unit preview --deadline "$(($(date +%s) + 300))"
```

On pressure, the preview considers completed Moonport scratch, unused Moonport
build caches, verified local raw payloads, Moonport tool caches, and Time
Machine snapshots in that order. Each step is followed by a fresh capacity
observation. Scratch and caches require proof that Moonport can dispense with
them. Snapshots are advisory.

To check one existing archive, add the entire group below to `simulate`:

```text
--out-root DIR --night-root DIR --id ID --revision N
--mount DIR --volume-uuid UUID --attempt-id ID
```

Use the same output and scheduler roots as the protection inventory, the run ID
and current revision shown there, and the mount path, volume UUID, and attempt
ID recorded for that archive. The source must share the pressured device. The
explicit archive must pass fresh receipt, payload and eligibility verification.
`NIGHT_NEXT_BYTES` supplies the optional demand budget, in decimal bytes.

An initial allow takes effect immediately. After pressure, two consecutive
allows at least 30 seconds apart are required. A relapse resumes at the next
untried step. Probes and confirmation share a 300-second budget and stop at the
earlier cutoff. Exit codes are 0 for allow, 75 for pause, 70 for a capacity
error, and 2 for incorrect arguments.

The scheduler saves capacity records in `runs/<date>/capacity.log` under its
night root. Reports are in `reports/<date>.md` and `latest.md`. A repeated
report gets a numbered filename. Proposed bytes are logical sizes backed by
eligible evidence. Net consumption is the first physical free reading minus
the last on the same device, including other activity. A negative number means
free space increased. The reports show these figures separately.

For an interrupted request, inspect its job file, report, log, and any partial
output before using the report's re-queue command. A command may have had side
effects before it stopped. Started requests are held or archived with their
recorded result. Eligible pending requests can continue in queue order. The
preview and scheduler do not reclaim space, copy archives, or provide an apply
option.
