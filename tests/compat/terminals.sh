# Debian's `script` and tmux on the pseudo-terminals: real programs that
# agree with `/test/pty`, or not. Run by busybox's shell
# (`busybox sh terminals.sh`, tests/kernel/main.zig). Prints a line for
# each failing check and one at the end; exits with the number that
# failed.
bb=${BUSYBOX:-/usr/bin/busybox}
dir=/tmp/compat-terminals
$bb rm -rf $dir
$bb mkdir -p $dir/bin $dir/work
$bb --install -s $dir/bin || { echo "terminals: --install failed"; exit 100; }
PATH=$dir/bin:/usr/bin
SCRIPT=${SCRIPT:-/usr/bin/script}
TMUX_BIN=${TMUX_BIN:-/usr/bin/tmux}
# The shell script(1) and tmux start: busybox's.
SHELL=$dir/bin/sh
export PATH SHELL
# tmux keeps its socket under TMUX_TMPDIR; HOME for its configuration
# (there is none: -f /dev/null).
HOME=$dir/work
TMUX_TMPDIR=$dir
TERM=xterm
export HOME TMUX_TMPDIR TERM
unset TMUX
cd $dir/work || exit 101
passed=0
failed=0

check() {
    name=$1
    want=$2
    shift 2
    got=$("$@" 2>&1)
    if [ "$got" = "$want" ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "terminals: FAIL $name: got [$got], expected [$want]"
    fi
}

# --- script(1): a command run on a pseudo-terminal, its output recorded.
# What the command wrote reaches the typescript with the terminal's
# newline translation (ONLCR: "\r\n").
check script-c "hi from script" sh -c "$SCRIPT -q -c 'echo hi from script' typescript | tr -d '\r'"
check script-file "hi from script" sh -c 'tr -d "\r" <typescript | grep -x "hi from script"'
check script-crlf "hi from script\\r" sh -c 'grep "^hi from script" typescript | od -An -c | tr -s " " | sed "s/^ //; s/ \\\\n\$//" | tr -d " " | sed "s/^hifromscript/hi from script/"'
check script-header "Script started" sh -c 'head -n 1 typescript | cut -c1-14'
check script-tty "/dev/pts/" sh -c "$SCRIPT -q -c tty /dev/null | tr -d '\r' | cut -c1-9"
check script-isatty "terminal" sh -c "$SCRIPT -q -c '[ -t 0 ] && [ -t 1 ] && echo terminal' /dev/null | tr -d '\r'"
check script-status "3" sh -c "$SCRIPT -q -e -c 'exit 3' /dev/null; echo \$?"
check script-stty "speed 38400 baud; line = 0;" sh -c "$SCRIPT -q -c 'stty' /dev/null | tr -d '\r' | head -n 1"
check script-size "24 80" sh -c "$SCRIPT -q -c 'stty rows 24 cols 80; stty size' /dev/null | tr -d '\r'"
check script-input "typed: hello" sh -c "echo hello | $SCRIPT -q -c 'read l; echo typed: \$l' /dev/null | tr -d '\r' | grep typed"
check script-log-io "out" sh -c "$SCRIPT -q -I in.log -O out.log -c 'echo out' >/dev/null && grep -c out out.log >/dev/null && echo out"
check script-timing "ok" sh -c "$SCRIPT -q -T tm.log -c 'echo timed' typescript2 >/dev/null && [ -s tm.log ] && echo ok"

# --- tmux: a server, a session, a window and a command in it, keys sent
# to it and its screen read back, a client attached through script(1) and
# detached.
tm() { $TMUX_BIN -f /dev/null "$@"; }
check tmux-new "" tm new-session -d -s compat -x 80 -y 24 "$dir/bin/sh"
check tmux-ls "compat: 1 windows" sh -c "$TMUX_BIN ls | cut -d' ' -f1-3"
check tmux-send "" tm send-keys -t compat 'echo hello from tmux' Enter
sleep 1
check tmux-capture "hello from tmux" sh -c "$TMUX_BIN capture-pane -p -t compat | grep -v echo | grep 'hello from tmux'"
check tmux-window "" tm new-window -d -t compat -n second "$dir/bin/sh -c 'echo in window two; sleep 300'"
sleep 1
check tmux-windows "0 1 second" sh -c "$TMUX_BIN list-windows -t compat -F '#{window_index} #{window_name}' | sort | tr '\n' ' ' | cut -d' ' -f1,3,4"
check tmux-capture2 "in window two" sh -c "$TMUX_BIN capture-pane -p -t compat:1 | grep 'in window two'"
check tmux-size "80x24" tm display-message -p -t compat:0 '#{pane_width}x#{pane_height}'
check tmux-pane-tty "/dev/pts/" sh -c "$TMUX_BIN display-message -p -t compat:0 '#{pane_tty}' | cut -c1-9"
check tmux-ctrl-c "back after Ctrl+C" sh -c "$TMUX_BIN send-keys -t compat:0 'sleep 100' Enter; sleep 1; $TMUX_BIN send-keys -t compat:0 C-c; sleep 1; $TMUX_BIN send-keys -t compat:0 'echo back after Ctrl+C' Enter; sleep 1; $TMUX_BIN capture-pane -p -t compat:0 | grep -x 'back after Ctrl+C'"
# A client attached on a terminal (script's), detached from outside; its
# input is kept open meanwhile.
check tmux-attach "[detached (from session compat)]" sh -c "(sleep 3; $TMUX_BIN detach-client -s compat) & sleep 5 | $SCRIPT -q -c '$TMUX_BIN attach -t compat' attach.log >/dev/null; tr -d '\r' <attach.log | grep -o '\[detached (from session compat)\]'"
check tmux-kill-window "" tm kill-window -t compat:1
check tmux-kill "" tm kill-server
check tmux-gone "no server" sh -c "$TMUX_BIN ls >/dev/null 2>&1 || echo no server"

echo "terminals: $passed passed, $failed failed"
cd /
rm -rf $dir
exit $failed
