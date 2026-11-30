# The leak check run on itself in the build sandbox, on any system: two snapshots of an unchanged
# home are the same file and compare equal; a changed, a new and a removed file are each named
# and compare exits 1; after-run names a file newer than its mark; a bad call exits 2.
{ pkgs, leakCheck }:

pkgs.runCommand "caf-leak-check-runs" { nativeBuildInputs = [ leakCheck ]; } ''
  set -u
  export HOME=$TMPDIR/home
  mkdir -p $HOME/.config/nvim
  echo 'export EDITOR=vi' > $HOME/.profile
  echo 'set number' > $HOME/.config/nvim/init.vim
  cd $TMPDIR

  caf-leak-check snapshot s1.txt
  caf-leak-check snapshot s2.txt
  cmp s1.txt s2.txt
  caf-leak-check compare s1.txt s2.txt

  echo 'export EDITOR=vim' >> $HOME/.profile
  mkdir -p $HOME/.config/git
  echo '[user]' > $HOME/.config/git/config
  rm $HOME/.config/nvim/init.vim
  caf-leak-check snapshot s3.txt
  st=0; caf-leak-check compare s1.txt s3.txt > d.txt || st=$?
  cat d.txt
  [ "$st" = 1 ]
  grep -q "^- \[file\] $HOME/.profile " d.txt
  grep -q "^+ \[file\] $HOME/.profile " d.txt
  grep -q "^- \[file\] $HOME/.config/git absent" d.txt
  grep -q "^+ \[file\] $HOME/.config/git/config " d.txt
  grep -q "^- \[file\] $HOME/.config/nvim/init.vim " d.txt

  # The clock files are stamped by is coarse, so the mark is set apart from both sides.
  find $HOME -exec touch -h -d '2000-01-01' {} +
  touch -d '2001-01-01' since.txt
  echo x > $HOME/written-by-a-run
  st=0; caf-leak-check after-run s3.txt s3.txt since.txt > r.txt || st=$?
  cat r.txt
  [ "$st" = 1 ]
  [ "$(cat r.txt)" = "+ [new-file] $HOME/written-by-a-run" ]

  st=0; caf-leak-check compare s1.txt 2> /dev/null || st=$?
  [ "$st" = 2 ]
  touch $out
''
