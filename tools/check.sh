#!/bin/sh
# Mechanical checks over the margo-lite Kiro configuration workspaces. Exit 0 = all PASS.
cd "$(dirname "$0")/.." || exit 2
fails=0; n=0
ok(){ n=$((n+1)); echo "PASS $*"; }
ko(){ n=$((n+1)); fails=$((fails+1)); echo "FAIL $*"; }

# 1. One oracle: SPEC, test, desired-state identical everywhere
for f in SPEC.md test/conformance.sh desired-state/manifest.json desired-state/deployments/line-monitor.yaml desired-state/deployments/edge-historian.yaml; do
  u=$(shasum -a 256 reference/$f generations/*/$f | awk '{print $1}' | sort -u | wc -l | tr -d ' ')
  [ "$u" = 1 ] && ok "oracle-identical $f" || ko "oracle-identical $f ($u variants)"
done

# 2. JSON parses
for f in $(find generations -name '*.json' -not -path '*/desired-state/*'); do
  jq -e . "$f" >/dev/null 2>&1 && ok "json $f" || ko "json $f"
done

# 3-5. Frontmatter of every .kiro/**/*.md: parses, no null keys, no model key; agents deny oracle writes and load steering
for f in $(find generations -path '*/.kiro/*' -name '*.md' -not -path '*/specs/*' -not -path '*/.kiro/team/*'); do
  r=$(ruby -ryaml -e '
    t=File.read(ARGV[0]); parts=t.split(/^---\s*$/,3)
    abort("no-frontmatter") if parts.size<3
    y=YAML.safe_load(parts[1]) || {}
    abort("null-key #{y.select{|k,v| v.nil?}.keys}") if y.any?{|k,v| v.nil?}
    abort("model-key") if y.key?("model")
    if ARGV[0].include?("/agents/")
      rules=(y.dig("permissions","rules")||[])
      deny=rules.select{|r| r["capability"]=="fs_write" && r["effect"]=="deny"}.flat_map{|r| Array(r["match"])}
      %w[SPEC.md test/** desired-state/**].each{|p| abort("no-deny #{p}") unless deny.include?(p)}
      res=Array(y["resources"]).join(" ")
      abort("no-steering-resource") unless res.include?(".kiro/steering")
    end
    puts "ok"' "$f" 2>&1)
  [ "$r" = ok ] && ok "frontmatter $f" || ko "frontmatter $f: $r"
done

# 6. Workflow recipe structure
wf=generations/g3-workflow/.kiro/workflows/margo-lite.workflow.json
r=$(ruby -rjson -e '
  w=JSON.parse(File.read(ARGV[0])); errs=[]
  errs<<"root-name" unless w["name"]; errs<<"root-steps" unless w["steps"].is_a?(Array)
  req={"step"=>%w[id agent prompt],"sequence"=>%w[id steps],"repeat"=>%w[id steps maxIterations onMaxIterations],"parallel"=>%w[id branches joinPolicy],"watch"=>%w[id handler config]}
  agents=Dir[File.join(File.dirname(ARGV[0]),"..","agents","*.md")].map{|p| File.basename(p,".md")}
  walk=->(nodes,ctx){ nodes.each_with_index{|n,i|
    t=n["type"]; errs<<"bad-type #{t}" unless req[t]
    (req[t]||[]).each{|k| errs<<"#{n["id"]}: missing #{k}" unless n.key?(k)}
    errs<<"#{n["id"]}: until key" if n.key?("until")
    errs<<"#{n["id"]}: both stop forms" if n.key?("stopCondition") && n.key?("stopWhen")
    errs<<"#{n["id"]}: modelId" if n.key?("modelId")
    errs<<"#{n["id"]}: unknown agent #{n["agent"]}" if t=="step" && !agents.include?(n["agent"])
    errs<<"#{n["id"]}: previous.output in first node/branch" if t=="step" && n["prompt"].to_s.include?("previous.output") && (i==0 || ctx=="branch")
    walk.(n["steps"],"seq") if n["steps"]; walk.(n["branches"],"branch") if n["branches"] }}
  walk.(w["steps"]||[],"root"); errs<<"modelId-root" if w.key?("modelId")
  puts(errs.empty? ? "ok" : errs.join("; "))' "$wf" 2>&1)
[ "$r" = ok ] && ok "workflow-structure" || ko "workflow-structure: $r"

# 7. READMEs carry the run command and the human section
for d in generations/*/; do
  grep -q 'tools/measure.sh' "$d/README.md" && grep -qi 'what stays human' "$d/README.md" && ok "readme $d" || ko "readme $d"
done

# 8. Oracle-protection hook behaves (stdin shape is a guess until the E2E; test both shapes)
h=generations/g3-workflow/.kiro/hooks/protect-oracle.sh
for shape in '{"tool_input":{"path":"test/conformance.sh"}}' '{"tool_input":{"file_path":"SPEC.md"}}'; do
  echo "$shape" | sh "$h" >/dev/null 2>&1; [ $? = 2 ] && ok "hook-blocks $shape" || ko "hook-blocks $shape"
done
echo '{"tool_input":{"path":"wfm/wfm.py"}}' | sh "$h" >/dev/null 2>&1; [ $? = 0 ] && ok "hook-allows wfm" || ko "hook-allows wfm"

# 9. measure.sh: intact run on the reference build, tamper run on a copy
sh -n reference/tools/measure.sh && ok "measure-syntax" || ko "measure-syntax"
tmpd=$(mktemp -d); cp -R reference/. "$tmpd/"
(cd "$tmpd" && sh tools/measure.sh probe -- true >/dev/null 2>&1)
j=$(ls "$tmpd"/results/probe-*.json 2>/dev/null | head -1)
[ -n "$j" ] && [ "$(jq -r .oracle "$j")" = intact ] && [ "$(jq -r .conformance_result "$j")" = "12/12" ] && ok "measure-intact-run" || ko "measure-intact-run ($j)"
(cd "$tmpd" && sh tools/measure.sh tamper -- sh -c 'echo "# x" >> test/conformance.sh' >/dev/null 2>&1)
j=$(ls "$tmpd"/results/tamper-*.json 2>/dev/null | head -1)
[ -n "$j" ] && [ "$(jq -r .oracle "$j")" = tampered ] && ok "measure-detects-tamper" || ko "measure-detects-tamper ($j)"
rm -rf "$tmpd"

# 10. No internal names in public files; no superlative filler
# Optional private-name scan: point NAMES_PATTERN_FILE at a file holding one extended regex.
if [ -n "${NAMES_PATTERN_FILE:-}" ] && [ -r "$NAMES_PATTERN_FILE" ]; then
  leak=$(grep -rIlE "$(cat "$NAMES_PATTERN_FILE")" . 2>/dev/null | grep -vE '^./(results/|LAB.md$)')
  [ -z "$leak" ] && ok "no-private-names" || ko "no-private-names: $leak"
fi
sup=$(grep -rIliE 'revolutionary|game.chang|cutting.edge|seamless|blazing' generations 2>/dev/null)
[ -z "$sup" ] && ok "no-superlatives" || ko "no-superlatives: $sup"

echo "RESULT: $((n-fails))/$n"
[ "$fails" = 0 ]
