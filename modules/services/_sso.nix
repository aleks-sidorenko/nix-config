# Who may reach what: the groups people belong to and sites admit.
let
  admins = "admins";
  family = "family";
in
{
  inherit admins family;
  # Vhost name of the sign-in portal.
  portal = "auth";
  groups = [
    admins
    family
  ];
}
