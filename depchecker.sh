#!/usr/bin/env bash
# Maven POM 의존/모듈 ASCII 다이어그램 (xmllint 전용, local-name() 사용, 안전 인용/트리밍/폴백 파서)
# 사용: ./test.sh [-d] [PROJECT_ROOT]
#  -d : 디버그 출력

set -euo pipefail
IFS=$'\n\t'

DEBUG=0
if [[ "${1:-}" == "-d" ]]; then
  DEBUG=1
  shift || true
fi

ROOT="${1:-.}"

have() { command -v "$1" >/dev/null 2>&1; }
have xmllint || { echo "[ERROR] xmllint 필요"; exit 1; }

dbg() { ((DEBUG)) && printf '[DEBUG] %s\n' "$*" >&2 || true; }

# ── 경로 헬퍼
rel() {
  local p="$1"
  if have realpath; then
    realpath --relative-to="$ROOT" "$p" 2>/dev/null && return 0
  fi
  p="${p#${ROOT}/}"
  p="${p#./}"
  [[ -z "$p" ]] && p="pom.xml"
  printf "%s\n" "$p"
}

# ── 문자열 트리밍
trim() { sed -e 's/^[[:space:]]\+//' -e 's/[[:space:]]\+$//' -e 's/\r$//' 2>/dev/null; }

# ── XPath 매크로 (네임스페이스 무시: local-name())
PX="//*[local-name()='project']"
PARENT="$PX/*[local-name()='parent']"
BUILD="$PX/*[local-name()='build']"
PLUGINS="$BUILD/*[local-name()='plugins']"
SB_PLUGIN="$PLUGINS/*[local-name()='plugin'][*[local-name()='artifactId' and text()='spring-boot-maven-plugin']]"

xstr()   {  # xmllint 결과를 항상 trim
  local file="$1" xp="$2"
  xmllint --xpath "string($xp)" "$file" 2>/dev/null | tr -d '\r' | trim || true
}
xcount() { xmllint --xpath "count($2)" "$1" 2>/dev/null | tr -d '\r' || echo 0; }

# 각 <module>을 인덱스로 하나씩 안전하게 추출 (+grep 폴백)
list_modules() {
  local pom="$1" cnt i val
  cnt="$(xcount "$pom" "$PX/*[local-name()='modules']/*[local-name()='module']")"
  cnt="${cnt%.*}"
  if [[ "${cnt:-0}" -gt 0 ]]; then
    for i in $(seq 1 "$cnt"); do
      val="$(xstr "$pom" "( $PX/*[local-name()='modules']/*[local-name()='module'] )[$i]")"
      [[ -n "$val" ]] && printf "%s\n" "$val"
    done
  else
    # 폴백: 주석 제거 후 module 태그 직접 파싱
    sed -E ':a;N;$!ba;s/<!--(.|\n)*?-->//g' "$pom" \
      | grep -oP '(?i)(?<=<module>)[^<]+(?=</module>)' \
      | sed 's/^[[:space:]]\+//; s/[[:space:]]\+$//' | sed '/^$/d' || true
  fi
}

# 의존성: groupId::artifactId::version (version 없을 수 있음) + grep 폴백
list_deps() {
  local pom="$1" cnt i gid aid ver out=()

  # 1) xmllint로 먼저 시도 (개수 세고 하나씩 뽑기)
  cnt="$(xcount "$pom" "$PX/*[local-name()='dependencies']/*[local-name()='dependency']")"
  cnt="${cnt%.*}"
  if [[ "${cnt:-0}" -gt 0 ]]; then
    for i in $(seq 1 "$cnt"); do
      gid="$(xstr "$pom" "( $PX/*[local-name()='dependencies']/*[local-name()='dependency'] )[$i]/*[local-name()='groupId']" | trim)"
      aid="$(xstr "$pom" "( $PX/*[local-name()='dependencies']/*[local-name()='dependency'] )[$i]/*[local-name()='artifactId']" | trim)"
      ver="$(xstr "$pom" "( $PX/*[local-name()='dependencies']/*[local-name()='dependency'] )[$i]/*[local-name()='version']" | trim)"
      [[ -n "$gid" && -n "$aid" ]] && out+=("$gid::$aid::$ver")
    done
  fi

  # 2) 폴백: xmllint가 0개라고 하면 주석 제거 후 grep/awk로 블록 파싱
  if [[ "${#out[@]}" -eq 0 ]]; then
    local xml; xml="$(sed -E ':a;N;$!ba;s/<!--(.|\n)*?-->//g' "$pom")"
    awk '
      BEGIN{IGNORECASE=1; RS="</[[:space:]]*dependency[[:space:]]*>"; FS="\n"}
      {
        block=$0
        if (block ~ /<dependency[^>]*>/) {
          gid=""; aid=""; ver=""
          if (match(block, /<groupId>[[:space:]]*([^<]+)[[:space:]]*<\/groupId>/, m)) gid=m[1]
          if (match(block, /<artifactId>[[:space:]]*([^<]+)[[:space:]]*<\/artifactId>/, m)) aid=m[1]
          if (match(block, /<version>[[:space:]]*([^<]+)[[:space:]]*<\/version>/, m)) ver=m[1]
          if (gid!="" && aid!="") printf "%s::%s::%s\n", gid, aid, ver
        }
      }
    ' <<<"$xml" \
    | sed '/^$/d' \
    | while read -r line; do printf "%s\n" "$line" | trim; done \
    | while read -r t;   do out+=("$t"); done
  fi

  printf "%s\n" "${out[@]}" 2>/dev/null
}

boot_classifier() {
  local pom="$1"
  xstr "$pom" "$SB_PLUGIN/*[local-name()='configuration']/*[local-name()='classifier']"
}
boot_excludes_lombok() {
  local pom="$1" c
  c="$(xcount "$pom" "$SB_PLUGIN/*[local-name()='configuration']/*[local-name()='excludes']/*[local-name()='exclude']/*[local-name()='artifactId'][text()='lombok']")"
  c="${c%.*}"; [[ "${c:-0}" -gt 0 ]] && echo "true" || echo "false"
}

# ── 맵 및 키
declare -A G A V PKG PG PA PV MODS DEPS BCLASS BEXCL GA2POM A2POM
declare -a RP_KEYS=()

# 모든 pom 수집
mapfile -t POMS < <(find "$ROOT" -name pom.xml -type f ! -path "*/target/*" | sort)
[[ ${#POMS[@]} -gt 0 ]] || { echo "[ERROR] pom.xml 없음"; exit 1; }

# 스캔
for p in "${POMS[@]}"; do
  rp="$(rel "$p")"
  [[ -z "$rp" ]] && continue

  g="$(xstr "$p" "$PX/*[local-name()='groupId']" | trim)"
  a="$(xstr "$p" "$PX/*[local-name()='artifactId']" | trim)"
  v="$(xstr "$p" "$PX/*[local-name()='version']" | trim)"
  pkg="$(xstr "$p" "$PX/*[local-name()='packaging']" | trim)"
  [[ -z "$pkg" ]] && pkg="jar"

  pg="$(xstr "$p" "$PARENT/*[local-name()='groupId']" | trim)"
  pa="$(xstr "$p" "$PARENT/*[local-name()='artifactId']" | trim)"
  pv="$(xstr "$p" "$PARENT/*[local-name()='version']" | trim)"

  # parent 상속 보정
  [[ -z "$g" && -n "$pg" ]] && g="$pg"
  [[ -z "$v" && -n "$pv" ]] && v="$pv"

  # artifactId는 필수
  [[ -z "$a" ]] && continue

  G["$rp"]="$g";  A["$rp"]="$a";  V["$rp"]="$v";  PKG["$rp"]="$pkg"
  PG["$rp"]="$pg"; PA["$rp"]="$pa"; PV["$rp"]="$pv"

  MODS["$rp"]="$(list_modules "$p" | tr '\n' ' ' || true)"
  DEPS["$rp"]="$(list_deps   "$p" | tr '\n' ' ' || true)"

  BCLASS["$rp"]="$(boot_classifier "$p")"
  BEXCL["$rp"]="$(boot_excludes_lombok "$p")"

  RP_KEYS+=("$rp")

  dbg "rp=$rp a=${A["$rp"]} v=${V["$rp"]} pkg=${PKG["$rp"]} parent=${PG["$rp"]}:${PA["$rp"]}:${PV["$rp"]}"
  dbg "  modules=${MODS["$rp"]-}"
  dbg "  deps=${DEPS["$rp"]-}"
done

# GA/AID 인덱스 (로컬 모듈 탐색용) — 생성 시에도 트리밍
for rp in "${RP_KEYS[@]}"; do
  g="${G["$rp"]-}"; a="${A["$rp"]-}"
  g="$(printf "%s" "$g" | trim)"; a="$(printf "%s" "$a" | trim)"
  if [[ -n "$g" && -n "$a" ]]; then
    GA2POM["$g::$a"]="$rp"
  fi
  if [[ -n "$a" ]]; then
    A2POM["$a"]="$rp"
  fi
done

# 루트 POM
ROOT_POM="$(rel "$ROOT/pom.xml")"
[[ -n "$ROOT_POM" && -f "$ROOT/$ROOT_POM" ]] || ROOT_POM="${RP_KEYS[0]}"

# ── 표시 유틸
label()   { local rp="$1"; printf "[ %s : %s ] (packaging: %s)" "${A["$rp"]:-?}" "${V["$rp"]:-}" "${PKG["$rp"]:-}"; }
parentln(){ local rp="$1"; [[ -n "${PG["$rp"]:-}${PA["$rp"]:-}${PV["$rp"]:-}" ]] && printf "(parent -> %s:%s:%s)" "${PG["$rp"]:-}" "${PA["$rp"]:-}" "${PV["$rp"]:-}"; }
plugin()  { local rp="$1"; local h=(); [[ -n "${BCLASS["$rp"]:-}" ]] && h+=("boot:classifier=${BCLASS["$rp"]}"); [[ "${BEXCL["$rp"]:-}" == "true" ]] && h+=("boot:exclude(lombok)"); ((${#h[@]})) && printf "{ %s }" "$(IFS='; '; echo "${h[*]}")"; }

# 로컬 모듈 간 의존성만 추출 (GA 매칭 → 실패 시 artifactId-only 매칭)
# 로컬 모듈 간 의존성만 추출 (느슨: artifactId-only)
local_deps_of() {
  local rp="$1" dep deps_str
  local dep_items=() out=() aid dst

  deps_str="${DEPS["$rp"]-}"
  # 공백/탭 → 줄바꿈으로 토큰화
  mapfile -t dep_items < <(printf "%s\n" "$deps_str" | tr ' \t' '\n' | sed '/^$/d')

  for dep in "${dep_items[@]}"; do
    # gid::aid::ver 형태에서 aid만 꺼냄
    IFS='::' read -r _ aid _ <<<"$dep"
    aid="$(printf "%s" "${aid:-}" | sed -e 's/^[[:space:]]\+//' -e 's/[[:space:]]\+$//')"
    [[ -z "$aid" ]] && continue
    # artifactId → 로컬 모듈 rp 매핑 (A2POM)만 사용
    dst="${A2POM["$aid"]-}"
    [[ -n "$dst" ]] && out+=("$dst")
  done

  printf "%s\n" "${out[@]:-}" | awk 'NF' | sort -u
}


# 부모 rp 기준 module의 pom 경로 계산
child_pom_rel() {
  local parent_rp="$1" module="$2"
  local parent_dir; parent_dir="$(dirname "$parent_rp")"
  local abs="$ROOT/$parent_dir/$module/pom.xml"
  rel "$abs"
}

# 재귀 트리 출력
print_tree() {
  local rp="$1" prefix="${2:-}"
  [[ -z "$rp" || -z "${A["$rp"]+x}" ]] && return 0

  echo "${prefix}$(label "$rp")  $(parentln "$rp") $(plugin "$rp")"

  # 로컬 의존성
  mapfile -t LDEPS < <(local_deps_of "$rp")
  if ((${#LDEPS[@]})); then
    echo "${prefix}  deps:"
    for d in "${LDEPS[@]}"; do
      [[ -z "$d" ]] && continue
      [[ -n "${A["$d"]+x}" ]] || continue
      echo "${prefix}    --> ${A["$d"]} : ${V["$d"]}"
    done
  fi

  # 모듈 재귀
  local mods_str child
  mods_str="${MODS["$rp"]-}"
  mapfile -t mods_arr < <(printf "%s\n" "$mods_str" | tr ' \t' '\n' | sed '/^$/d')
  dbg "  expand modules for $rp => ${mods_arr[*]:-<none>}"
  for mod in "${mods_arr[@]:-}"; do
    [[ -z "$mod" ]] && continue
    child="$(child_pom_rel "$rp" "$mod")"
    dbg "    mod=$mod child=$child exists=$([[ -f "$ROOT/$child" ]] && echo yes || echo no)"
    [[ -n "$child" && -f "$ROOT/$child" ]] || continue
    [[ -n "${A["$child"]+x}" ]] || continue
    echo "${prefix}  ==>( module ) $mod"
    print_tree "$child" "  $prefix"
  done
}

# 간선 요약
# 완전 느슨+독립 파서: 파일 다시 훑어서 artifactId 기반으로 로컬-로컬 간선 생성
print_edges_summary() {
  echo
  echo "# -------------------------"
  echo "# Summary: Inter-module dependency edges (local only)"
  echo "# -------------------------"

  # 1) 모든 로컬 모듈의 artifactId 집합 (aid_set)
  #    이미 상단에서 RP_KEYS/A 맵이 채워져 있다는 가정이지만,
  #    여기서는 안전하게 파일을 다시 읽어 보강한다.
  declare -A AID_OF_RP RP_OF_AID
  local rp file aid

  for rp in "${RP_KEYS[@]}"; do
    [[ -z "$rp" ]] && continue
    file="$ROOT/$rp"
    # 프로젝트 artifactId만 추출(plugins 등과 구분): 첫 번째 <project>/<artifactId>
    aid="$(xmllint --xpath "string(//*[local-name()='project']/*[local-name()='artifactId'][1])" "$file" 2>/dev/null | sed -e 's/^[[:space:]]\+//' -e 's/[[:space:]]\+$//')"
    [[ -z "$aid" ]] && aid="${A["$rp"]-}"
    [[ -z "$aid" ]] && continue
    AID_OF_RP["$rp"]="$aid"
    RP_OF_AID["$aid"]="$rp"
  done

  # 2) 각 POM의 <dependencies>에서 artifactId들만 추출 → 로컬 모듈과 매칭하여 간선 출력
  #    (xmllint 실패 대비: 주석 제거 후 awk로 dependency 블록 파싱)
  declare -A EDGE_SEEN
  local deps_xml dep_aid dst_rp src_aid

  for rp in "${RP_KEYS[@]}"; do
    [[ -z "$rp" ]] && continue
    file="$ROOT/$rp"
    src_aid="${AID_OF_RP["$rp"]-}"
    [[ -z "$src_aid" ]] && continue

    # dependency 블록 파싱 (네임스페이스/개행/주석 안전)
    deps_xml="$(sed -E ':a;N;$!ba;s/<!--(.|\n)*?-->//g' "$file")"
    awk '
      BEGIN{IGNORECASE=1; RS="</[[:space:]]*dependency[[:space:]]*>"; FS="\n"}
      {
        block=$0
        if (block ~ /<dependency[^>]*>/) {
          if (match(block, /<artifactId>[[:space:]]*([^<]+)[[:space:]]*<\/artifactId>/, m)) {
            print m[1]
          }
        }
      }
    ' <<<"$deps_xml" \
    | sed -e 's/^[[:space:]]\+//' -e 's/[[:space:]]\+$//' -e '/^$/d' \
    | while read -r dep_aid; do
        [[ -z "$dep_aid" ]] && continue
        dst_rp="${RP_OF_AID["$dep_aid"]-}"
        [[ -z "$dst_rp" ]] && continue         # 외부 라이브러리는 무시
        # 중복 간선 제거 키
        key="${src_aid}__${AID_OF_RP["$dst_rp"]}"
        [[ -n "${EDGE_SEEN["$key"]+x}" ]] && continue
        EDGE_SEEN["$key"]=1
        printf "%s  -->  %s\n" "$src_aid" "${AID_OF_RP["$dst_rp"]}"
      done
  done | sort -u
}


# ===== rules/changes 출력 유틸 =====

# rp(예: project/webmvc/core/pom.xml)의 디렉터리 경로를 패턴으로 변환
_rules_paths_from_rp() {
  local rp="$1" d paths=()
  d="$(dirname "$rp")"    # 예: project/webmvc/core
  if [[ "$d" == "." ]]; then
    paths+=("pom.xml")
  else
    # 자신 디렉터리 전체 + 자신의 pom.xml
    paths+=("$d/**/*")
    paths+=("$d/pom.xml")
    # 상위 aggregator pom.xml 들도 포함 (parent pom 바뀌면 빌드 트리거)
    local cur="$d"
    while [[ -n "$cur" && "$cur" != "." ]]; do
      paths+=("$cur/pom.xml")
      cur="$(dirname "$cur")"
    done
    paths+=("pom.xml")
  fi

  printf "%s\n" "${paths[@]}" | awk 'NF' | sort -u
}

# (느슨한) 로컬 의존성의 **전이 폐쇄**(transitive closure) 수집
_collect_transitive_local_deps() {
  local src="$1"
  declare -n _out="$2"     # 출력용 연관배열 참조

  # DFS
  local stack=("$src") cur dep
  while ((${#stack[@]})); do
    cur="${stack[-1]}"; unset 'stack[-1]'
    [[ -n "$cur" && -z "${_out["$cur"]+x}" ]] || continue
    _out["$cur"]=1

    # 느슨 매칭(local_deps_of가 느슨 매칭 되도록 이미 교체되었음)
    mapfile -t _deps < <(local_deps_of "$cur")
    for dep in "${_deps[@]:-}"; do
      [[ -z "$dep" ]] && continue
      # 아직 방문 안했으면 push
      [[ -z "${_out["$dep"]+x}" ]] && stack+=("$dep")
    done
  done
}

# 단일 모듈(rp)용 rules:changes 블록 출력
print_rules_changes_for() {
  local rp="$1"
  [[ "${PKG["$rp"]-}" == "pom" ]] && return 0
  [[ -z "${A["$rp"]+x}" ]] && return 0

  # job 이름 = 폴더명(join with -)
  local dir_name job_name
  dir_name="$(dirname "$rp")"
  [[ "$dir_name" == "." ]] && dir_name="root"
  job_name="${dir_name//\//-}"

  # 전이 의존 수집
  declare -A reach=()
  _collect_transitive_local_deps "$rp" reach
  reach["$rp"]=1

  # 패턴 수집
  declare -A PATS=()
  local node pat
  for node in "${!reach[@]}"; do
    while IFS= read -r pat; do
      [[ -n "$pat" ]] && PATS["$pat"]=1
    done < <(_rules_paths_from_rp "$node")
  done

  # 정렬 후 한 줄씩 출력
  mapfile -t _sorted < <(printf "%s\n" "${!PATS[@]}" | sort -u)

  echo
  echo "${job_name}:"
  echo "  rules:"
  echo "    - changes:"
  for pat in "${_sorted[@]}"; do
    echo "        - ${pat}"
  done
}


# 전 모듈(실행형/라이브러리) rules:changes 전체 출력
# -------------------------
# 전 모듈 rules:changes 전체 출력 (YAML 형식 정렬 + 폴더명 기반)
# -------------------------
print_rules_changes_all() {
  echo
  echo "# -------------------------"
  echo "# Suggested rules:changes per module (transitive deps included)"
  echo "# -------------------------"

  local rp
  for rp in "${RP_KEYS[@]}"; do
    [[ "${PKG["$rp"]-}" == "pom" ]] && continue  # aggregator 제외
    [[ -z "${A["$rp"]+x}" ]] && continue
    print_rules_changes_for "$rp"
  done
}



# ── 실행
echo "# Root Aggregator Tree"
print_tree "$(rel "$ROOT/pom.xml")"
print_edges_summary
print_rules_changes_all
