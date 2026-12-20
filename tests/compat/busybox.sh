# busybox's applets against what they print on Linux: a broad check of
# the calls the standard utilities make. Run by busybox's own shell
# (`busybox sh busybox.sh`, tests/kernel/main.zig), with every applet
# installed as a link in a directory of its own. Prints a line for each
# failing check and one at the end; exits with the number that failed.
bb=${BUSYBOX:-/usr/bin/busybox}
dir=/tmp/compat-busybox
$bb rm -rf $dir
$bb mkdir -p $dir/bin $dir/work
$bb --install -s $dir/bin || { echo "busybox: --install failed"; exit 100; }
PATH=$dir/bin
export PATH
cd $dir/work || exit 101
passed=0
failed=0

# check NAME EXPECTED COMMAND...: the command's output (both streams) is
# EXPECTED exactly.
check() {
    name=$1
    want=$2
    shift 2
    got=$("$@" 2>&1)
    if [ "$got" = "$want" ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "busybox: FAIL $name: got [$got], expected [$want]"
    fi
}
# sh NAME EXPECTED SCRIPT: the same of a shell command line.
shc() {
    name=$1
    want=$2
    check "$name" "$want" sh -c "$3"
}

# Files and directories.
printf 'one\ntwo\nthree\n' >a.txt
check cat "one
two
three" cat a.txt
check cp "one" sh -c 'cp a.txt b.txt && head -n 1 b.txt'
check mv "gone
moved" sh -c 'mv b.txt c.txt && { [ -e b.txt ] || echo gone; } && [ -f c.txt ] && echo moved'
check rm "removed" sh -c 'rm c.txt && [ ! -e c.txt ] && echo removed'
check mkdir "d/e/f" sh -c 'mkdir -p d/e/f && find d -type d | sort | tail -n 1'
check rmdir "empty" sh -c 'rmdir d/e/f && rmdir d/e && rmdir d && [ ! -e d ] && echo empty'
check touch "0" sh -c 'touch t0 && wc -c <t0 | tr -d " "'
check ln "one" sh -c 'ln -s a.txt link && head -n 1 link'
check readlink "a.txt" readlink link
check realpath "$dir/work/a.txt" realpath link
check ln-hard "2" sh -c 'ln a.txt hard && stat -c %h a.txt'
check ls "a.txt hard link t0" sh -c 'ls | tr "\n" " " | sed "s/ $//"'
check ls-l "lrwxrwxrwx link -> a.txt" sh -c 'ls -l link | awk "{print \$1, \$9, \$10, \$11}"'
check chmod "-rwx------" sh -c 'chmod 700 t0 && ls -l t0 | cut -c1-10'
check stat "14 regular file" stat -c '%s %F' a.txt
check du "4" sh -c 'du -k a.txt | cut -f1'
check basename "a" basename /x/y/a.txt .txt
check dirname "/x/y" dirname /x/y/a.txt
check pwd "$dir/work" pwd
check find "./a.txt ./hard" sh -c 'find . -type f -name "*a*" | sort | tr "\n" " " | sed "s/ $//"'
check find-exec "3 ./a.txt" sh -c 'find . -name a.txt -exec wc -l {} \; | tr -s " "'
check mktemp "ok" sh -c 'f=$(mktemp) && [ -f "$f" ] && rm "$f" && echo ok'
check dd "1+0 records in
1+0 records out" sh -c 'dd if=/dev/zero of=z bs=512 count=1 2>&1 | sed "s/,.*//"'
check dd-size "512" stat -c %s z
check cmp "z t0 differ: char 1, line 1" sh -c 'printf x >t1; printf y >t2; cmp t1 t2 | sed "s/t1/z/;s/t2/t0/"'
check diff "--- x
+++ y
@@ -1 +1 @@
-x
+y" sh -c 'echo x >x; echo y >y; diff -u x y | sed "s/	.*//"'

# Text.
check grep "two" grep tw a.txt
check grep-c "2" grep -c -e one -e two a.txt
check grep-v "one
three" grep -v two a.txt
check grep-E "two
three" grep -E '^t(wo|hree)$' a.txt
check sed "one
2
three" sed 's/two/2/' a.txt
check sed-n "two" sed -n 2p a.txt
check awk "3 13" awk '{ n++; c += length($0) + 1 } END { print n, c - 1 }' a.txt
check awk-F "b" sh -c 'echo a:b:c | awk -F: "{ print \$2 }"'
check sort "one
three
two" sort a.txt
check sort-nr "10
9
1" sh -c 'printf "9\n10\n1\n" | sort -nr'
check uniq "a 2
b 1" sh -c 'printf "a\na\nb\n" | uniq -c | awk "{print \$2, \$1}"'
check wc "3 3 14" sh -c 'wc a.txt | awk "{print \$1, \$2, \$3}"'
check head "one" head -n 1 a.txt
check tail "three" tail -n 1 a.txt
check tail-c "ree" sh -c 'tail -c 4 a.txt | tr -d "\n"'
check cut "b" sh -c 'echo a,b,c | cut -d, -f2'
check tr "ONE" sh -c 'echo one | tr a-z A-Z'
check tr-d "on" sh -c 'echo one | tr -d e'
check tac "three
two
one" tac a.txt
check rev "eno" sh -c 'echo one | rev'
check nl "1	one" sh -c 'nl -ba a.txt | head -n 1 | sed "s/^ *//"'
check paste "one,two,three" paste -sd, a.txt
check fold "abc
def" sh -c 'echo abcdef | fold -w 3'
check expand "a       b" sh -c 'printf "a\tb\n" | expand'
check od "0000000 141 142 012
0000003" sh -c 'echo ab | od -b'
check hexdump "00000000  61 62 0a                                          |ab.|
00000003" sh -c 'echo ab | hexdump -C'
check base64 "aGVsbG8K hello" sh -c 'a=$(echo hello | base64); echo "$a $(echo "$a" | base64 -d)"'
check md5sum "b1946ac92492d2347c6235b4d2611184" sh -c 'echo hello | md5sum | cut -d" " -f1'
check sha256sum "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03" sh -c 'echo hello | sha256sum | cut -d" " -f1'
check tee "x
x" sh -c 'echo x | tee tee.out && cat tee.out'
check xargs "a b c" sh -c 'printf "a\nb\nc\n" | xargs echo'
check xargs-n "a b
c" sh -c 'printf "a b c" | xargs -n 2'
check seq "1 2 3" sh -c 'seq 3 | tr "\n" " " | sed "s/ $//"'
check printf "x=007 y=ab" printf 'x=%03d y=%s\n' 7 ab
check expr "6" expr 2 \* 3
check expr-match "3" expr abc : '.*'
check test "yes" sh -c 'test -f a.txt && test ! -d a.txt && [ 2 -lt 3 ] && echo yes'
check yes "y
y" sh -c 'yes | head -n 2'
check strings "hello world" sh -c 'printf "\001hello world\002" | strings'
check xxd "00000000: 6162 0a                                  ab." sh -c 'echo ab | xxd'
check sha1sum "f572d396fae9206628714fb2ce00f72e94f2258f" sh -c 'echo hello | sha1sum | cut -d" " -f1'
check factor "12: 2 2 3" factor 12
check bc "4" sh -c 'echo "2 + 2" | bc'
check dc "6" sh -c 'echo "2 3 * p" | dc'
check getopt " -a -b x --" getopt ab: -a -b x
check truncate "100" sh -c 'truncate -s 100 tr.dat && stat -c %s tr.dat'
check fallocate "8192" sh -c 'fallocate -l 8192 fa.dat && stat -c %s fa.dat'
check install "-rwxr-xr-x" sh -c 'install -m 755 a.txt inst && ls -l inst | cut -c1-10'
check link-unlink "gone" sh -c 'link a.txt l2 && unlink l2 && [ ! -e l2 ] && echo gone'
check mkfifo "through the fifo" sh -c 'mkfifo ff && { echo through the fifo >ff & } && cat ff'
check dos2unix "a" sh -c 'printf "a\r\n" | dos2unix | od -c | head -n 1 | awk "{print \$2}"'
check uuencode "hi" sh -c 'echo hi | uuencode x | uudecode -o -'
check patch "patched" sh -c 'echo old >pf; printf -- "--- pf\n+++ pf\n@@ -1 +1 @@\n-old\n+patched\n" | patch -p0 >/dev/null && cat pf'
check which "$dir/bin/sh" which sh
check sync "ok" sh -c 'sync && echo ok'
check shred-u "gone" sh -c 'cp a.txt sh.dat && shred -u sh.dat && [ ! -e sh.dat ] && echo gone'

# Archives.
check tar "./a.txt
./t0" sh -c 'tar -cf ../a.tar ./a.txt ./t0 && tar -tf ../a.tar'
check tar-x "one" sh -c 'mkdir x1 && cd x1 && tar -xf ../../a.tar && head -n 1 a.txt'
check gzip "one" sh -c 'cp a.txt g.txt && gzip g.txt && [ ! -e g.txt ] && zcat g.txt.gz | head -n 1'
check gunzip "3" sh -c 'gunzip g.txt.gz && wc -l <g.txt'
check tar-z "one" sh -c 'tar -czf ../a.tgz a.txt && mkdir x2 && tar -xzf ../a.tgz -C x2 && head -n 1 x2/a.txt'
check bzip2 "three" sh -c 'bzip2 -c a.txt | bunzip2 | tail -n 1'
check cpio "a.txt" sh -c 'echo a.txt | cpio -o -H newc 2>/dev/null | cpio -t 2>/dev/null'

# Files told apart by device and inode number: two names of one file are
# one file to `tar`, `cp -a` and `du`; a mount point is a device of its
# own (what `mountpoint` and `find -xdev` go by).
check tar-hard "2" sh -c 'tar -cf ../h.tar a.txt hard && mkdir x3 && tar -xf ../h.tar -C x3 && stat -c %h x3/a.txt'
# (`cp -a` says it cannot set a directory's times.)
check cp-a-hard "2 same" sh -c 'mkdir h1 && cp a.txt h1/ && ln h1/a.txt h1/b.txt && { cp -a h1 h2 2>/dev/null; true; } && [ "$(stat -c %i h2/a.txt)" = "$(stat -c %i h2/b.txt)" ] && echo "$(stat -c %h h2/a.txt) same"'
check du-hard "8" sh -c 'mkdir h3 && dd if=/dev/zero of=h3/f bs=4096 count=2 2>/dev/null && ln h3/f h3/g && du -k -s h3 | cut -f1'
check mount-dev "other
same" sh -c "[ \$(stat -c %d /tmp) != \$(stat -c %d /) ] && echo other; [ \$(stat -c %d $dir) = \$(stat -c %d /tmp) ] && echo same"
check find-xdev "0 1" sh -c "echo \$(find /tmp/.. -xdev -maxdepth 2 -path /tmp/../tmp/compat-busybox | wc -l) \$(find /tmp -xdev -maxdepth 1 -path $dir | wc -l)"

# The shell.
check sh-for "1 2 3" sh -c 'for i in 1 2 3; do printf "%s " $i; done | sed "s/ $//"'
check sh-while "3" sh -c 'i=0; while [ $i -lt 3 ]; do i=$((i + 1)); done; echo $i'
check sh-case "b" sh -c 'case bar in f*) echo f ;; b*) echo b ;; esac'
check sh-func "hi there" sh -c 'f() { echo "hi $1"; }; f there'
check sh-heredoc "a
b" sh -c 'cat <<EOF
a
b
EOF'
check sh-subshell "inner outer" sh -c 'x=outer; (x=inner; printf "%s " $x); echo $x'
check sh-status "1 0" sh -c 'false; a=$?; true; echo $a $?'
check sh-redirect "err" sh -c 'echo err >&2'
check sh-trap "trapped" sh -c 'trap "echo trapped" EXIT; true'
check sh-script "args: x y" sh -c 'printf "echo args: \$@\n" >s.sh && sh s.sh x y'
check sh-exec "#!" sh -c 'printf "#!/bin/sh\necho ok\n" >e.sh && chmod +x e.sh && head -c 2 e.sh'
check sh-bg "done 0" sh -c 'sleep 0.1 & wait $!; echo done $?'
check sh-pipe-status "0" sh -c 'echo x | grep -q x; echo $?'
check sh-ifs "a|b|c" sh -c 'v=a:b:c; IFS=:; set -- $v; IFS="|"; echo "$*"'
check sh-arith "42" sh -c 'echo $(( (6 * 8) - 6 ))'
check sh-read "b a" sh -c 'echo "a b" | { read x y; echo $y $x; }'

# Processes, signals, time.
check sleep "ok" sh -c 'sleep 1 && echo ok'
# Whether ash says "Terminated" for a job taken by `wait` depends on when
# its SIGCHLD handler reaped it (on Linux as well): only the status is
# compared.
check kill "143" sh -c 'exec 2>/dev/null; sleep 10 & p=$!; kill $p; wait $p; echo $?'
check kill-0 "alive" sh -c 'kill -0 $$ && echo alive'
check kill-l "TERM" kill -l 15
check timeout "Terminated
143" sh -c 'timeout -s TERM 1 sleep 5; echo $?'
# The child of `sleep 30 &` is in the table from its fork on, but its
# execve may not have happened when ps or pidof reads it: what it shows
# is then still the shell's. Look again for a moment before judging.
check ps "sleep 30" sh -c 'sleep 30 & p=$!; for i in 1 2 3 4 5 6 7 8 9 10; do out=$(ps -o pid,args | awk -v p=$p "\$1 == p { print \$2, \$3 }"); [ "$out" = "sleep 30" ] && break; usleep 200000; done; echo "$out"; kill $p'
check pidof "1" sh -c 'sleep 30 & p=$!; for i in 1 2 3 4 5 6 7 8 9 10; do pidof sleep | tr " " "\n" | grep -qx $p && { echo 1; break; }; usleep 200000; done; kill $p'
check env "B=2" sh -c 'env -i A=1 B=2 env | grep B'
check env-u "unset" sh -c 'X=1 env -u X sh -c "echo \${X:-unset}"'
check date "1970-01-01 00:00:00" date -u -d @0 '+%Y-%m-%d %H:%M:%S'
check date-now "ok" sh -c '[ "$(date +%Y)" -ge 2025 ] && echo ok'
check uptime "ok" sh -c 'uptime | grep -q "load average" && echo ok'
check uname "Linux x86_64" uname -sm
check id "0 0" sh -c 'echo $(id -u) $(id -g)'
check whoami "root" whoami
check nproc "ok" sh -c '[ "$(nproc)" -ge 1 ] && echo ok'
check free "Mem:" sh -c 'free | awk "NR == 2 { print \$1 }"'
check df "ok" sh -c 'df / >/dev/null && echo ok'
check hostname "ok" sh -c '[ -n "$(hostname)" ] && echo ok'
cat >sid.sh <<'EOF'
ps -o pid,sid | awk -v p=$$ '$1 == p && $2 == p { print "new session" }'
EOF
check setsid "new session" setsid sh sid.sh
check taskset "ok" sh -c 'taskset -p $$ | grep -q "affinity mask" && echo ok'
check renice "ok" sh -c 'sleep 5 & p=$!; renice -n 3 -p $p >/dev/null && echo ok; kill $p'
check time "ok" sh -c 'time -p true 2>&1 | grep -q "^real" && echo ok'
check top "ok" sh -c 'top -b -n 1 | grep -q PID && echo ok'
check usleep "ok" sh -c 'usleep 1000 && echo ok'
check mount "ok" sh -c 'mount | grep -q " / " && echo ok'
check sysctl "kernel.ostype = Linux" sysctl kernel.ostype

# The network, on the loopback interface: busybox's own web server and
# client, and nc.
check ifconfig "ok" sh -c 'ifconfig lo | grep -q "127.0.0.1" && echo ok'
check ip "ok" sh -c 'ip addr show lo | grep -q "inet 127.0.0.1" && echo ok'
mkdir www
echo "served by busybox httpd" >www/index.html
httpd -p 127.0.0.1:8099 -h www
check httpd-wget "served by busybox httpd" wget -q -O - http://127.0.0.1:8099/index.html
check wget-404 "wget: server returned error: HTTP/1.1 404 Not Found" wget -q -O - http://127.0.0.1:8099/none
kill $(pidof httpd) 2>/dev/null
check nc "over nc" sh -c 'nc -l -p 8098 >nc.out & p=$!; sleep 0.3; echo over nc | nc 127.0.0.1 8098; wait $p; cat nc.out'
check netstat "ok" sh -c 'nc -l -p 8097 >/dev/null & p=$!; sleep 0.3; netstat -ltn | grep -q ":8097" && echo ok; kill $p'

check true "0" sh -c 'true; echo $?'
check false "1" sh -c 'false; echo $?'

echo "busybox: $passed passed, $failed failed"
rm -rf $dir
exit $failed
