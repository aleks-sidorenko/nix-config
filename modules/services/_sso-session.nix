# Install-test helpers for a signed-in visitor, shared by the aspects whose
# checks need a session.
{ lib, portalName }:
rec {
  call = method: command: "machine.${method}(${builtins.toJSON command})";
  curl =
    serverName: format: "curl -sk -o /dev/null -w '${format}' --resolve ${serverName}:443:127.0.0.1";
  status = serverName: curl serverName "%{http_code}";
  jar = id: "/tmp/authelia-${id}.cookies";
  # The harness gives every account the password `test`.
  signIn =
    id:
    call "wait_until_succeeds" ''[ "$(${status portalName} -c ${jar id} -H 'Content-Type: application/json' -d ${
      lib.escapeShellArg (
        builtins.toJSON {
          username = id;
          password = "test";
          keepMeLoggedIn = false;
        }
      )
    } https://${portalName}/api/firstfactor)" = 200 ]'';
}
