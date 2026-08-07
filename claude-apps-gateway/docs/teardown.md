# Teardown

The stack imports the VPC, VPN, application and database subnets, Route 53 private
hosted zone, and ACM certificate. Deleting `ClaudeGatewayStack` does not delete
those prerequisites.

From the project root:

```bash
./destroy.sh
```

The script shows the AWS account and stack, requires an explicit confirmation,
checks RDS deletion protection, deletes the CloudFormation stack, and waits for
completion. It optionally deletes the dedicated Entra application when
`DELETE_ENTRA_APP=true`.

## Data-retention guard

When `RETAIN_DATA=true`, RDS deletion protection is enabled and CloudFormation
cannot delete the stack. Choose deliberately:

- Keep the stack and database, or
- set `RETAIN_DATA=false`, run `./deploy.sh` to update the stack, verify a backup
  or export exists, then run `./destroy.sh`.

Changing to `RETAIN_DATA=false` also changes the database removal policy from
snapshot to destroy. Do not do this for data you need to retain.

## Entra application

The default teardown retains the Entra application, service principal, role
assignments, and credentials so an environment can be recreated with the same
client ID. To remove the dedicated app after the AWS stack is gone:

```bash
DELETE_ENTRA_APP=true ./destroy.sh
```

Deleting the app invalidates its client secrets and removes the enterprise
application. The local `.env` is retained as an audit/redeployment record; delete
it manually only after confirming you no longer need those identifiers.

## Verify the boundary

After teardown, confirm that:

- `ClaudeGatewayStack` no longer exists.
- The existing VPC, VPN, hosted zone, certificate and supplied subnets remain.
- Any RDS snapshot or exported audit data required by policy is present.
- The Entra app remains or was deleted according to your choice.
