{ den, lib, ... }:
let
  arr = import ./_arr.nix { inherit den; };
in
{
  den.aspects.services.sonarr = arr.manager {
    name = "sonarr";
    title = "Sonarr";
    port = 8989;
    category = "series";
  };

  evalTests = {
    # Authelia matches the cleaned path and query against the whole pattern.
    arr-bypass-regex = {
      expr = lib.genAttrs [ "/api" "/api/v3/series" "/api?apikey=x" "/initialize.json" "/apifoo" "/" ] (
        path: builtins.match arr.apiBypass path != null
      );
      expected = {
        "/api" = true;
        "/api/v3/series" = true;
        "/api?apikey=x" = true;
        "/initialize.json" = false;
        "/apifoo" = false;
        "/" = false;
      };
    };
  };
}
