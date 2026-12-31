# Scenarios

These are the recorded surprises behind the Diagnose tests, printed as an operator sees them. They are
not assertions; the assertions are in `test/`. The holder rows show the derived certainty and the
caveats that weaken the claim. Run them with the extension installed and a superuser connection:

```bash
make scenarios
```

- `s1_states.sql`: idle, idle in transaction and active sessions, showing the release order and the
  separate transaction age.
- `s2_hidden.sql`: the same inventory read without `pg_read_all_stats`, showing one not-established
  row rather than zero or a made-up role.
- `s3_caps.sql`: a role connection limit shown as context, not as a headroom or a runway.

They use `dblink` to create real client sessions. That is a fixture requirement, not a dependency of
the extension.
