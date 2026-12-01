# Who may reach what: the groups people belong to and sites admit.
let
  admins = "admins";
  family = "family";
in
{
  inherit admins family;
  groups = [
    admins
    family
  ];
}
