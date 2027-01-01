# Accept one active login, including names used before vault migration.
.items as $items |
[ "login-server-admin", "matrix-server-admin", "server-admin"
  | $items[.] | select(. != null) ] |
select(length == 1) | .[0] |
select(.kind == "login" and (._archived | not) and (._duplicates | not)) |
select([.user, .password] | all(type == "string" and length > 0)) |
{user, password, updated}
