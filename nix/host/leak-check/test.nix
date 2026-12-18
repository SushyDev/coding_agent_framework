# The leak check in a NixOS VM: a host with a user of its own, alice, who has a shell rc, a git
# config, an editor config and a running user service that listens on TCP. The test snapshots
# alice, switches the VM to the same configuration with the pool host on (as an operator's apply
# does), snapshots again, runs a stand-in job as `caf` over ssh, and snapshots after it. Both
# compares must find nothing, and caf's user, units, socket, PATH, linger, slice and sandbox
# must be there and work.
#
# With `break = true` it is the break instead: the same host, switched to two configurations
# that each leak one way (a package on every user's PATH, a line in /etc/profile), and each
# compare must fail and name the leak. It is not one of the flake's checks.
{ pkgs, lib, nixpkgs, nixosModule, leakCheck, break ? false }:

let
  keys = import "${nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
  check = "${leakCheck}/bin/caf-leak-check";
  revision = "0123456789abcdef0123456789abcdef01234567";

  pool = {
    services.caf-host = {
      enable = true;
      authorizedKeyFile = pkgs.writeText "framework.pub" keys.snakeOilPublicKey;
      inherit revision;
      # The app's toolchain: here the database's client, so the job can run psql.
      packages = [ pkgs.postgresql_17 ];
      postgres = {
        enable = true;
        package = pkgs.postgresql_17;
      };
      limits = {
        cpuWeight = 20;
        memoryMax = "1G";
      };
      wireguard = {
        enable = true;
        privateKeyFile = "/var/lib/caf-secrets/wireguard.key";
        address = [ "10.70.0.2/24" ];
        peers = [
          {
            publicKey = "PLACEHOLDERplaceholderPLACEHOLDERplacehold0=";
            allowedIPs = [ "10.70.0.1/32" ];
          }
        ];
      };
    };
  };

  # Alice's own user service: it listens on a TCP port of hers.
  aliceService = pkgs.writeText "alice-echo.service" ''
    [Unit]
    Description=alice's own echo server
    [Service]
    ExecStart=${pkgs.socat}/bin/socat TCP-LISTEN:8123,bind=127.0.0.1,fork,reuseaddr EXEC:${pkgs.coreutils}/bin/cat
    [Install]
    WantedBy=default.target
  '';

  aliceSetup = pkgs.writeShellScript "alice-setup" ''
    set -eu
    printf 'export EDITOR=vim\nalias ll="ls -l"\n' > ~/.bashrc
    printf '[ -f ~/.bashrc ] && . ~/.bashrc\n' > ~/.bash_profile
    printf '[user]\n\tname = Alice\n\temail = alice@example.invalid\n' > ~/.gitconfig
    printf 'set number\n' > ~/.vimrc
    mkdir -p ~/.config/systemd/user
    cp ${aliceService} ~/.config/systemd/user/alice-echo.service
    export XDG_RUNTIME_DIR=/run/user/$(id -u)
    systemctl --user daemon-reload
    systemctl --user enable --now alice-echo.service
  '';

  # The stand-in for a framework job: it writes in caf's home, starts and ends a process, and
  # reaches caf's database on its socket. It prints what the test reads back.
  job = pkgs.writeText "job.sh" ''
    set -eu
    echo "path=$PATH"
    # A program on the host's PATH alone: the job must not find it.
    echo "hello=$(command -v hello || echo absent)"
    # Every program the framework runs here is in the profile itself.
    missing=
    for n in sh bash mkdir rm mv flock rsync git dtach env ps kill sleep tail head wc cat mkfifo \
      nice uname nc locale tmux curl systemd-run systemctl psql postgres initdb pg_ctl wg wg-quick; do
      [ -x "/etc/profiles/per-user/caf/bin/$n" ] || missing="$missing $n"
    done
    echo "missing=$missing"
    # A scope runs in the job's own environment; a unit in the user manager's. Neither may read
    # stdin, which holds the rest of this script.
    sh=$(command -v sh)
    systemd-run --user --scope --collect --quiet "$sh" -c 'echo "scope=$PATH"' </dev/null
    systemd-run --user --collect --quiet --pipe --wait "$sh" -c \
      'echo "unit=$PATH"; echo "unithello=$(command -v hello || echo absent)"' </dev/null
    echo "git=$(command -v git)"
    echo "psql=$(command -v psql)"
    echo "lc=$LC_ALL"
    mkdir -p ~/runs/1
    echo done > ~/runs/1/out
    sleep 300 &
    pid=$!
    echo "cgroup=$(cat /proc/$pid/cgroup)"
    kill $pid
    wait $pid || true
    kill -0 $pid 2>/dev/null && echo "alive=yes" || echo "alive=no"
    echo "role=$(psql -h ~/postgres/run -d postgres -Atc 'select current_user')"
  '';

  leaks = {
    leak-package.configuration = {
      imports = [ pool ];
      environment.systemPackages = [ pkgs.postgresql_17 ];
    };
    leak-profile.configuration = {
      imports = [ pool ];
      environment.extraInit = "export CAF_LEAK=1";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = if break then "caf-host-leak-break" else "caf-host-leak";

  nodes.machine = {
    imports = [ nixosModule ];
    services.openssh.enable = true;
    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
      linger = true;
    };
    virtualisation.memorySize = 2048;
    virtualisation.additionalPaths = [ leakCheck pkgs.socat ];
    # A program on every user's PATH that caf's profile lacks: a job as caf must not find it.
    environment.systemPackages = [ pkgs.hello ];
    # The host before the apply is a specialization too, `off`, the same configuration: a VM
    # test's booted system and its specializations differ by the boot loader's package (grub),
    # which would show on alice's PATH.
    specialisation = { off.configuration = { }; } // (if break then leaks else { pool.configuration = pool; });
  };

  testScript = ''
    import shlex

    def alice(cmd):
        return machine.succeed(f"su -l alice -c {shlex.quote(cmd)}")

    def snapshot(name):
        alice(f"${check} snapshot /tmp/leak/{name}.txt")
        machine.copy_from_machine(f"/tmp/leak/{name}.txt", "")

    def compare(before, after, mode="compare", since=""):
        status, out = machine.execute(
            f"su -l alice -c '${check} {mode} /tmp/leak/{before}.txt /tmp/leak/{after}.txt {since}'"
        )
        print(f"{mode} {before} {after}: exit {status}\n{out}")
        return status, out

    def switch(to):
        machine.succeed(f"/run/booted-system/specialisation/{to}/bin/switch-to-configuration test")

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")
    alice("mkdir -p /tmp/leak && ${aliceSetup}")
    machine.wait_until_succeeds("ss -Hltn | grep -q 127.0.0.1:8123")
    echo_pid = machine.succeed("systemctl --user -M alice@ show -p MainPID --value alice-echo.service").strip()
    # The operator's own step before an apply: the WireGuard key, on the host, outside the store.
    machine.succeed("mkdir -p -m 0700 /var/lib/caf-secrets")
    machine.succeed("${pkgs.wireguard-tools}/bin/wg genkey > /var/lib/caf-secrets/wireguard.key")
    machine.succeed("chmod 0600 /var/lib/caf-secrets/wireguard.key")
    switch("off")
    snapshot("before")
  '' + (if break then ''
    switch("leak-package")
    snapshot("leak-package")
    status, out = compare("before", "leak-package")
    assert status == 1, "a package on every user's PATH was not caught"
    assert "+ [which] psql=/run/current-system/sw/bin/psql" in out, out

    switch("off")
    snapshot("back")
    status, out = compare("before", "back")
    assert status == 0, "the host did not return to its first state"

    switch("leak-profile")
    snapshot("leak-profile")
    status, out = compare("before", "leak-profile")
    assert status == 1, "a line in /etc/profile was not caught"
    assert "+ [env] CAF_LEAK=1" in out, out
    assert "+ [system-file] /etc/profile " in out, out
  '' else ''
    with subtest("joining the pool leaves alice unchanged"):
        switch("pool")
        machine.wait_for_unit("caf-postgres.service")
        machine.wait_for_unit("user@450.service")
        snapshot("joined")
        status, out = compare("before", "joined")
        assert status == 0, f"joining changed alice:\n{out}"

    with subtest("the caf user, its units and its socket are there"):
        machine.succeed("[ \"$(id -u caf)\" = 450 ] && [ \"$(id -g caf)\" = 450 ]")
        machine.succeed("[ \"$(cat /etc/caf-host/revision)\" = ${revision} ]")
        machine.succeed("loginctl show-user caf -p Linger | grep -qx Linger=yes")
        machine.succeed("test -S /var/lib/caf/postgres/run/.s.PGSQL.5432")
        machine.succeed("[ \"$(stat -c %a /var/lib/caf/postgres/run)\" = 700 ]")
        machine.wait_for_unit("caf-wireguard.service")
        machine.succeed("ip -br addr show caf0 | grep -q 10.70.0.2/24")
        machine.succeed("${pkgs.wireguard-tools}/bin/wg show caf0 private-key | grep -q .")
        machine.succeed("${pkgs.wireguard-tools}/bin/wg show caf0 peers | grep -qx PLACEHOLDERplaceholderPLACEHOLDERplacehold0=")

    with subtest("caf-postgres runs as caf, with no network of its own, writing only the home"):
        pid = machine.succeed("systemctl show -p MainPID --value caf-postgres.service").strip()
        machine.succeed(f"[ \"$(stat -c %U /proc/{pid})\" = caf ]")
        machine.succeed(f"[ \"$(readlink /proc/{pid}/ns/net)\" != \"$(readlink /proc/1/ns/net)\" ]")
        machine.succeed(f"[ -z \"$(nsenter -t {pid} -n ss -Hltn)\" ]")
        machine.fail("ss -Hltn | grep -q ':5432 '")
        machine.succeed(f"awk '$5 == \"/\" {{ print $6 }}' /proc/{pid}/mountinfo | grep -q '^ro'")
        machine.succeed(f"awk '$5 == \"/var/lib/caf\" {{ print $6 }}' /proc/{pid}/mountinfo | grep -q '^rw'")

    with subtest("a job runs as caf over ssh, on its own PATH, in its slice"):
        # The host's own users still find the host's program.
        alice("command -v hello")
        machine.succeed("install -m 0600 ${keys.snakeOilPrivateKey} /root/framework-key")
        alice("touch /tmp/leak/since")
        out = machine.succeed(
            "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "
            "-i /root/framework-key caf@localhost sh -s < ${job}"
        )
        print(out)
        got = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
        assert got["path"] == "/etc/profiles/per-user/caf/bin", got["path"]
        assert got["hello"] == "absent", got["hello"]
        assert got["missing"] == "", got["missing"]
        assert got["scope"] == got["path"], got["scope"]
        assert got["unit"] == got["path"], got["unit"]
        assert got["unithello"] == "absent", got["unithello"]
        assert got["git"] == "/etc/profiles/per-user/caf/bin/git", got["git"]
        assert got["psql"] == "/etc/profiles/per-user/caf/bin/psql", got["psql"]
        assert got["lc"] == "C.UTF-8", got["lc"]
        assert "/user.slice/user-450.slice/" in got["cgroup"], got["cgroup"]
        assert got["alive"] == "no", got["alive"]
        assert got["role"] == "caf", got["role"]
        machine.succeed("[ \"$(cat /var/lib/caf/runs/1/out)\" = done ]")
        machine.succeed("systemctl show -p CPUWeight --value user-450.slice | grep -qx 20")
        machine.succeed("systemctl show -p MemoryMax --value user-450.slice | grep -qx 1073741824")

    with subtest("the run leaves alice unchanged"):
        snapshot("ran")
        status, out = compare("joined", "ran", mode="after-run", since="/tmp/leak/since")
        assert status == 0, f"the run changed alice:\n{out}"
        status, out = compare("before", "ran")
        assert status == 0, f"alice differs from before joining:\n{out}"

    with subtest("alice's own service kept running through it all"):
        machine.succeed("systemctl --user -M alice@ is-active alice-echo.service")
        now = machine.succeed("systemctl --user -M alice@ show -p MainPID --value alice-echo.service").strip()
        assert now == echo_pid, f"alice's service restarted: {echo_pid} then {now}"
        machine.succeed("ss -Hltn | grep -q 127.0.0.1:8123")
  '');
}
