# The starter exercise

Before anyone writes `road new`, the starter (examples/starter) should be enough for a
developer or coding agent who has only it and the gems' public docs. This exercise
checks that, and stays as a smoke test.

## Run a trial

1. Copy the files examples/starter/FILES lists, plus TICKET.md, into a new empty
   directory. Keep the Gemfile's release tags, so the gems install as a user's would.
2. Give the participant that directory, a Spinel checkout at `Road::SPINEL`, and these
   rules: read only the directory and the installed gems (their docs/ are the public
   docs); don't change the Gemfile's road or spin-off lines; use throwaway databases;
   deploy nothing. Ask them to note the time before the first command and at the first
   201 for a POST with a SKU, and to report every gap, guess and API that did not exist.
3. Grade the submission independently:

   ```sh
   SPINEL_ROOT=/path/to/spinel bin/starter-check --exercise /path/to/submission
   ```

   It copies the submission (without build output, bundle, git or databases) into a fresh directory, installs road from this
   checkout's HEAD and spin-off v0.8.3 as packages, and runs the submission's bin/check
   (its test on CRuby, road-build as its README says, the test natively). Then it replays
   expected/sku.txt on Rack and natively. The replay upgrades a database the starter
   made, then covers create, a duplicate SKU, Unicode, missing and blank SKUs, invalid
   input, fetch, missing items, a restart and migrating again. JSON keys are compared
   sorted.

   Without `--exercise` it checks the starter itself against expected/base.txt.
4. Record the results in results/ (toolchain, times, gaps, invented APIs, grader output),
   and fix the starter or docs where the trial found ambiguity.

One trial shows where the starter is unclear; it does not measure productivity.
