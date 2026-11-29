# PW-044 evidence

From the Android 15 emulator (`PaperWarden_API_35`, x86_64), debug build, 2026-11-29, rerun with #84's merge test and #67's corpus:

- `tests.txt`: the seven device tests of `integration_test/transform_service_test.dart`, all passed.
- `android-x64-emulator.jsonl`: one line per corpus PDF, rewritten through the isolated service.
- `killed-job.txt`: the slow repair with time to finish, then the same job killed at its time limit.
