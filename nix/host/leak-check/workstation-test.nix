# The workstation role in a NixOS VM (F-467). The host has the operator's own user, alice, and
# another user, bob. The test snapshots both with the leak check, switches the VM to the same
# configuration with the workstation role on (as an operator's apply does), and snapshots again:
# bob is unchanged, and alice changed by the `caf` group alone. A stand-in for the embedding
# app's service runs as caf: it writes a file and starts a tmux server whose socket the group
# reaches, as the framework's does with `operator_user`. Alice reads the file, attaches to the
# server and types into the session, and writes no file of caf's; bob does none of these. The
# app's secret comes from its secrets file, and the unit in the store does not hold it.
{ pkgs, lib, nixosModule, leakCheck }:

let
  check = "${leakCheck}/bin/caf-leak-check";
  tmux = "/etc/profiles/per-user/caf/bin/tmux";
  sock = "/var/lib/caf/framework/tmux.sock";

  # The stand-in app: what the framework's tree does at its start, in the smallest form. Its
  # unit's mask makes the file 0640 and the directory 0750. tmux makes its socket 0600 whatever
  # the mask, keeps a mode set on it after, and lets in only the users `server-access` names: the
  # app opens it to the group, as `Tmux.CLI` with `operator:` does. The session runs `cat`, so
  # what alice types shows in its pane.
  app = pkgs.writeShellScript "caf-app-stand-in" ''
    set -eu
    mkdir -p "$HOME/framework"
    echo "a row" > "$HOME/framework/caf.db"
    printf '%s\n' "''${APP_SECRET:-none}" > "$HOME/framework/secret-seen"
    tmux -S ${sock} new-session -d -s agent cat
    tmux -S ${sock} server-access -a alice
    chmod g+rw ${sock}
    touch "$HOME/framework/ready"
    exec sleep infinity
  '';

  workstation = {
    services.caf-host = {
      enable = true;
      role = "workstation";
      revision = "0123456789abcdef0123456789abcdef01234567";
      postgres = {
        enable = true;
        package = pkgs.postgresql_17;
      };
      workstation = {
        operator = "alice";
        app = {
          enable = true;
          execStart = "${app}";
          secretsFile = "/run/caf-test/app.env";
        };
      };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "caf-host-workstation";

  nodes.machine = {
    imports = [ nixosModule ];
    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
    };
    users.users.bob = {
      isNormalUser = true;
      uid = 1001;
    };
    virtualisation.memorySize = 2048;
    virtualisation.additionalPaths = [ leakCheck ];
    # The host before the apply is a specialisation too, as in the leak test, so the two differ
    # only by the role.
    specialisation = {
      off.configuration = { };
      workstation.configuration = workstation;
    };
  };

  testScript = ''
    import shlex

    def as_user(user, cmd):
        return machine.succeed(f"su -l {user} -c {shlex.quote(cmd)}")

    def fails_as(user, cmd):
        machine.fail(f"su -l {user} -c {shlex.quote(cmd)}")

    def snapshot(user, name):
        as_user(user, f"${check} snapshot /tmp/leak-{user}/{name}.txt")

    def compare(user):
        status, out = machine.execute(
            f"su -l {user} -c '${check} compare /tmp/leak-{user}/before.txt /tmp/leak-{user}/after.txt'"
        )
        print(f"compare {user}: exit {status}\n{out}")
        return status, out

    def switch(to):
        machine.succeed(f"/run/booted-system/specialisation/{to}/bin/switch-to-configuration test")

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "mkdir -p /run/caf-test && (umask 077 && echo APP_SECRET=s3cret > /run/caf-test/app.env)"
    )
    for user in ["alice", "bob"]:
        as_user(user, f"mkdir -p /tmp/leak-{user}")
    switch("off")
    snapshot("alice", "before")
    snapshot("bob", "before")

    with subtest("the role changes bob not at all, and alice by the caf group alone"):
        switch("workstation")
        machine.wait_for_unit("caf-postgres.service")
        machine.wait_for_unit("caf-app.service")
        machine.wait_for_file("/var/lib/caf/framework/ready")
        snapshot("alice", "after")
        snapshot("bob", "after")
        status, out = compare("bob")
        assert status == 0, f"the role changed bob:\n{out}"
        status, out = compare("alice")
        lines = [l for l in out.splitlines() if l.startswith(("- ", "+ "))]
        gone = [l[2:] for l in lines if l.startswith("- ")]
        came = [l[2:] for l in lines if l.startswith("+ ")]
        assert status == 1 and len(gone) == 1 and len(came) == 1, f"alice changed otherwise:\n{out}"
        assert gone[0].startswith("[uid] ") and came[0] == gone[0] + ",450(caf)", out

    with subtest("the app and the agents' database run as caf"):
        for unit in ["caf-app", "caf-postgres"]:
            pid = machine.succeed(f"systemctl show -p MainPID --value {unit}.service").strip()
            machine.succeed(f"[ \"$(stat -c %U /proc/{pid})\" = caf ]")
        machine.succeed("[ \"$(stat -c %U:%G:%a /var/lib/caf)\" = caf:caf:750 ]")
        machine.succeed("[ \"$(stat -c %U:%G:%a /var/lib/caf/framework/caf.db)\" = caf:caf:640 ]")
        # The group reads and writes the socket, which a client's connect needs; tmux sets the
        # owner's and group's execute bits by itself while a client is attached.
        owner, group, mode = machine.succeed("stat -c '%U %G %a' ${sock}").split()
        print(f"socket: {owner}:{group} {mode}")
        assert (owner, group) == ("caf", "caf") and mode[1] in "67" and mode[2] == "0", mode
        server = machine.succeed("pgrep -u caf -f 'tmux -S ${sock}' | head -n 1").strip()
        assert server, "no tmux server of caf's"

    with subtest("the app's secret comes from its secrets file, not from the store"):
        machine.succeed("[ \"$(cat /var/lib/caf/framework/secret-seen)\" = s3cret ]")
        unit = machine.succeed("systemctl show -p FragmentPath --value caf-app.service").strip()
        machine.succeed(f"grep -q /run/caf-test/app.env {unit}")
        machine.fail(f"grep -q s3cret $(readlink -f {unit})")

    with subtest("alice reads every file and attaches to the session"):
        as_user("alice", "ls /var/lib/caf/framework")
        assert as_user("alice", "cat /var/lib/caf/framework/caf.db").strip() == "a row"
        assert "agent:" in as_user("alice", "${tmux} -S ${sock} list-sessions")
        as_user("alice", "${tmux} -S ${sock} capture-pane -p -t agent")

    with subtest("alice types into the session"):
        as_user("alice", "${tmux} -S ${sock} send-keys -t agent 'typed by alice' Enter")
        machine.wait_until_succeeds(
            "su -l alice -c '${tmux} -S ${sock} capture-pane -p -t agent' | grep -q 'typed by alice'"
        )

    with subtest("alice writes nothing of caf's"):
        fails_as("alice", "touch /var/lib/caf/framework/new")
        fails_as("alice", "echo more >> /var/lib/caf/framework/caf.db")
        fails_as("alice", "rm -f /var/lib/caf/framework/caf.db")
        fails_as("alice", "mkdir /var/lib/caf/mine")
        machine.succeed("[ \"$(cat /var/lib/caf/framework/caf.db)\" = 'a row' ]")

    with subtest("bob reads nothing of caf's and attaches to nothing"):
        fails_as("bob", "ls /var/lib/caf")
        fails_as("bob", "cat /var/lib/caf/framework/caf.db")
        fails_as("bob", "${tmux} -S ${sock} list-sessions")
  '';
}
