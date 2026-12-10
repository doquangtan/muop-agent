#!/bin/sh
# Lấy danh sách tiến trình kèm CPU và RAM của máy. Script chạy qua stdin của shell trên máy đích.
#
# Đầu ra (mỗi dòng một bản ghi, các trường cách nhau bằng `|`, trường cuối là lệnh và có thể chứa `|`):
#   H|clk|cpus|mem_total_kb|interval_s                                   (dòng đầu)
#   P|pid|ppid|user|state|cpu_pct|rss_kb|mem_pct|elapsed_s|command      (mỗi tiến trình)
#   C|nhan|pct                                                          (CPU theo nhân, "all" là tổng; Linux)
#
# Linux: CPU được đo bằng hiệu số jiffies của /proc/<pid>/stat trong khoảng 1 giây (giống top).
# macOS (không có /proc): dùng %CPU của ps, là trung bình từ lúc tiến trình khởi động.
set -u

if [ -r /proc/self/stat ]; then
  T=$(mktemp -d 2>/dev/null) || exit 1
  trap 'rm -rf "$T"' EXIT
  cat > "$T/prog.awk" <<'AWK'
BEGIN {
  # Giá trị mặc định khi máy không có getconf (đa số Linux đều là 100 và 4096)
  if (clk + 0 <= 0) clk = 100
  if (page + 0 <= 0) page = 4096
  if (cpus + 0 <= 0) cpus = 1
}
# Tách các trường sau "(comm)" của một dòng /proc/<pid>/stat. Trả về số trường.
function parse_stat(line, out,    rest, n) {
  if (!match(line, /\) /)) return 0
  rest = substr(line, RSTART + RLENGTH)
  n = split(rest, out, " ")
  return n
}
# Bỏ n trường đầu của một dòng, phần còn lại là lệnh
function drop_fields(s, n,    i) {
  for (i = 0; i < n; i++) sub(/^[ \t]*[^ \t]+/, "", s)
  sub(/^[ \t]+/, "", s)
  return s
}
FILENAME == fa {
  if (parse_stat($0, f) >= 13) ta[$1] = f[12] + f[13]
}
FILENAME == fb {
  if (parse_stat($0, f) >= 22) {
    tb[$1] = f[12] + f[13]
    rss[$1] = f[22]
  }
}
FILENAME == fp {
  # pid ppid user uid stat etimes args. `ps` cắt tên user dài (ví dụ "Surveil+"), nên tra lại theo uid
  pid = $1
  ppid[pid] = $2
  user[pid] = $3
  uid[pid] = $4
  st[pid] = $5
  et[pid] = $6
  cmd[pid] = drop_fields($0, 6)
  order[++n] = pid
}
FILENAME == "/etc/passwd" {
  split($0, pw, ":")
  if (pw[3] != "" && !(pw[3] in pwname)) pwname[pw[3]] = pw[1]
}
END {
  dt = u2 - u1
  if (dt <= 0) dt = 1
  printf "H|%s|%s|%s|%s\n", clk, cpus, memtotal, dt
  for (i = 1; i <= n; i++) {
    pid = order[i]
    if (!(pid in tb)) continue
    d = tb[pid] - (pid in ta ? ta[pid] : 0)
    if (d < 0) d = 0
    cpu = d / clk / dt * 100
    rss_kb = rss[pid] * page / 1024
    mem = memtotal > 0 ? rss_kb / memtotal * 100 : 0
    u = user[pid]
    if (u ~ /\+$/ && (uid[pid] in pwname)) u = pwname[uid[pid]]
    printf "P|%s|%s|%s|%s|%.1f|%d|%.1f|%s|%s\n", pid, ppid[pid], u, st[pid], cpu, rss_kb, mem, et[pid], cmd[pid]
  }
}
AWK
  # CPU theo nhân (giống htop): so hai mẫu /proc/stat. idle gồm cả iowait, như htop.
  cat > "$T/cores.awk" <<'AWK'
FNR == 1 { file++ }
{
  name = $1
  total = 0
  for (i = 2; i <= NF; i++) total += $i
  idle = $5 + $6
  if (file == 1) {
    t1[name] = total
    i1[name] = idle
  } else if (name in t1) {
    span = total - t1[name]
    idle_span = idle - i1[name]
    pct = span > 0 ? (span - idle_span) / span * 100 : 0
    label = (name == "cpu") ? "all" : substr(name, 4)
    printf "C|%s|%.1f\n", label, pct
  }
}
AWK
  ps -eo pid=,ppid=,user=,uid=,stat=,etimes=,args= > "$T/ps" 2>/dev/null
  cat /proc/[0-9]*/stat > "$T/a" 2>/dev/null
  grep '^cpu' /proc/stat > "$T/c1" 2>/dev/null
  u1=$(cut -d' ' -f1 /proc/uptime)
  sleep 1
  cat /proc/[0-9]*/stat > "$T/b" 2>/dev/null
  grep '^cpu' /proc/stat > "$T/c2" 2>/dev/null
  u2=$(cut -d' ' -f1 /proc/uptime)
  awk -f "$T/cores.awk" "$T/c1" "$T/c2"
  awk -v fa="$T/a" -v fb="$T/b" -v fp="$T/ps" \
    -v u1="$u1" -v u2="$u2" \
    -v clk="$(getconf CLK_TCK 2>/dev/null || echo 100)" \
    -v page="$(getconf PAGESIZE 2>/dev/null || echo 4096)" \
    -v cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)" \
    -v memtotal="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)" \
    -f "$T/prog.awk" "$T/a" "$T/b" "$T/ps" /etc/passwd
else
  # macOS: ps -o pcpu là trung bình theo thời gian sống của tiến trình
  memtotal=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 ))
  cpus=$(sysctl -n hw.ncpu 2>/dev/null || echo 1)
  printf 'H|1|%s|%s|1\n' "$cpus" "$memtotal"
  ps -axo pid=,ppid=,user=,stat=,pcpu=,rss=,etime=,command= 2>/dev/null | awk -v memtotal="$memtotal" '
  function etime_seconds(s,    days, hms, parts, n) {
    days = 0
    if (index(s, "-") > 0) { split(s, p, "-"); days = p[1]; s = p[2] }
    n = split(s, parts, ":")
    if (n == 3) return days * 86400 + parts[1] * 3600 + parts[2] * 60 + parts[3]
    if (n == 2) return days * 86400 + parts[1] * 60 + parts[2]
    return days * 86400 + parts[1]
  }
  function drop_fields(s, n,    i) {
    for (i = 0; i < n; i++) sub(/^[ \t]*[^ \t]+/, "", s)
    sub(/^[ \t]+/, "", s)
    return s
  }
  {
    rss_kb = $6 + 0
    mem = memtotal > 0 ? rss_kb / memtotal * 100 : 0
    printf "P|%s|%s|%s|%s|%.1f|%d|%.1f|%d|%s\n", $1, $2, $3, $4, $5 + 0, rss_kb, mem, etime_seconds($7), drop_fields($0, 7)
  }'
fi
