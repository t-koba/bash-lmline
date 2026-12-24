#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: refresh membership uses the ID-only extractor without narrowing removals.
source "$repo_dir/lmline/profiles.bash"

# Unit: the ID-only extractor matches the candidate first column byte-for-byte
# across object fallback, strings, invalid entries, and TSV metacharacters.
mixed='{"data":[{"id":"explicit","model":"ignored-model","name":"ignored-name","slug":"ignored-slug"},{"model":"fallback-model"},{"name":"fallback-name"},{"slug":"fallback-slug"},{"id":123},{"id":null,"model":"null-falls-through"},{"id":false,"name":"false-falls-through"},{"id":"","model":""},{"model":""},{"id":"gone,model"},"plain-string","",42,null,false,true,{"foo":"bar"},[1,2],{"id":null}]}'
ids=$(printf '%s\n' "$mixed" | profile_extract_model_ids '.data[]') || fail 'ID extractor failed on mixed catalog'
candidates=$(printf '%s\n' "$mixed" | profile_extract_model_candidates '.data[]') || fail 'candidate extractor failed on mixed catalog'
candidate_ids=$(cut -f1 <<<"$candidates")
[[ "$ids" == "$candidate_ids" ]] || fail "ID-only output differs from candidate first column: [$ids] vs [$candidate_ids]"

# Object fallback precedence and tostring.
fallback_ids=$(printf '%s\n' "$mixed" | profile_extract_model_ids '.data[]')
grep -Fxq 'explicit' <<<"$fallback_ids" || fail 'object id fallback missed explicit id'
grep -Fxq 'fallback-model' <<<"$fallback_ids" || fail 'object id fallback missed .model'
grep -Fxq 'fallback-name' <<<"$fallback_ids" || fail 'object id fallback missed .name'
grep -Fxq 'fallback-slug' <<<"$fallback_ids" || fail 'object id fallback missed .slug'

# The slug is modality evidence even when another field supplies the ID:
# slug-only, slug+name, slug+id objects and the bare string form of a
# non-language model are all filtered, while a language slug imports.
slug_json='{"data":[{"slug":"image-generation-v1"},{"slug":"image-generation-v1","name":"Image Gen"},{"slug":"image-generation-v1","id":"img-1"},"image-generation-v1",{"slug":"gpt-5"}]}'
slug_records=$(printf '%s\n' "$slug_json" | profile_extract_model_records '.data[]') || fail 'slug modality record extraction failed'
[[ "$slug_records" == $'gpt-5\t' ]] || fail "slug modality filtering kept non-language models: [$slug_records]"
grep -Fq $'gpt-5\t' <<<"$slug_records" || fail 'language slug model was filtered out'
ok 'slug modality evidence filters non-language models in every entry form'
# Free-form description text neither qualifies nor disqualifies: models whose
# descriptions mention embedding, reranking or image generation but carry no
# structured modality declaration stay candidates on the infer/endpoint path.
prose_json='{"data":[{"id":"chatty-1","description":"Great for image generation and embeddings","endpoints":["/v1/chat/completions"]},{"id":"chatty-2","description":"An embedding model for reranking"}]}'
prose_records=$(printf '%s\n' "$prose_json" | profile_extract_model_records '.data[]') || fail 'prose-description record extraction failed'
[[ "$prose_records" == $'chatty-1\tchat\nchatty-2\t' ]] || fail "description prose changed modality filtering: [$prose_records]"
ok 'description prose does not disqualify catalog models'
grep -Fxq '123' <<<"$fallback_ids" || fail 'object numeric id was not stringified'
grep -Fxq 'null-falls-through' <<<"$fallback_ids" || fail 'null id did not fall through to .model'
grep -Fxq 'false-falls-through' <<<"$fallback_ids" || fail 'false id did not fall through to .name'
grep -Fxq 'gone,model' <<<"$fallback_ids" || fail 'comma ID was not preserved'

# String entries pass through; all other values and empty IDs are omitted.
grep -Fxq 'plain-string' <<<"$fallback_ids" || fail 'string entry was not passed through'
[[ $(printf '%s\n' "$fallback_ids" | grep -c '^$' || true) == 0 ]] || fail 'empty IDs were not omitted'
! grep -Fxq '42' <<<"$fallback_ids" || fail 'numeric entry was not omitted'
! grep -Fxq 'true' <<<"$fallback_ids" || fail 'boolean entry was not omitted'
! grep -Fxq 'foo' <<<"$fallback_ids" || fail 'object without an ID was not omitted'
invalid_id_json='{"data":[{"id":"a\tb"}]}'
if printf '%s\n' "$invalid_id_json" | profile_extract_model_ids '.data[]' >/dev/null 2>&1; then fail 'tab ID must be rejected as unrepresentable' ; fi
if printf '%s\n' "$invalid_id_json" | profile_extract_model_candidates '.data[]' >/dev/null 2>&1; then fail 'candidate extractor accepted an unrepresentable tab ID' ; fi
[[ $(printf '%s\n' "$mixed" | profile_extract_model_ids '.data[]' | wc -l) == "$(printf '%s\n' "$mixed" | profile_extract_model_candidates '.data[]' | wc -l)" ]] || fail 'ID-only row count differs from candidate row count'

# A literal prefix skips classification for rejected IDs without narrowing membership.
prefix_json='{"data":[{"id":"match/a","task":"text-generation","api_format":"chat"},{"id":"skip/b","task":"text-generation","api_format":"chat"},{"id":"match\\literal","task":"text-generation","api_format":"chat"},"match-string","skip-string"]}'
prefix_membership_file=$(mktemp "${TMPDIR:-/tmp}/lmline-prefix-membership.XXXXXX") || fail 'could not create prefix membership fixture'
trap 'rm -f "$prefix_membership_file"' EXIT
prefix_candidates=$(printf '%s\n' "$prefix_json" | profile_extract_model_candidates '.data[]' 'match' '' '' "$prefix_membership_file") || fail 'prefix candidate extraction failed'
expected_prefix_ids=$'match/a\nmatch\\literal\nmatch-string'
expected_membership_ids=$'match/a\nskip/b\nmatch\\literal\nmatch-string\nskip-string'
[[ $(cut -f1 <<<"$prefix_candidates") == "$expected_prefix_ids" ]] || fail 'prefix filtering changed candidate IDs or literal backslashes'
[[ $(cat "$prefix_membership_file") == "$expected_membership_ids" ]] || fail 'prefix filtering narrowed membership IDs'
prefix_records=$(printf '%s\n' "$prefix_json" | profile_extract_model_records '.data[]' 'match') || fail 'prefix record extraction failed'
[[ $(cut -f1 <<<"$prefix_records") == "$expected_prefix_ids" ]] || fail 'prefix filtering changed extracted records'
grep -Fq $'match/a\tchat' <<<"$prefix_records" || fail 'prefix-matched task classification was skipped'

# Custom selectors still define both candidate and implicit membership rows.
custom_prefix_json='{"data":[{"id":"match-selected","selected":true},{"id":"skip-selected","selected":true},{"id":"match-unselected","selected":false}]}'
custom_prefix_file=$(mktemp "${TMPDIR:-/tmp}/lmline-custom-prefix.XXXXXX") || fail 'could not create custom prefix fixture'
trap 'rm -f "$prefix_membership_file" "$custom_prefix_file"' EXIT
custom_prefix_candidates=$(printf '%s\n' "$custom_prefix_json" | profile_extract_model_candidates '.data[] | select(.selected)' 'match' '' '' "$custom_prefix_file") || fail 'custom prefix extraction failed'
[[ $(cut -f1 <<<"$custom_prefix_candidates") == 'match-selected' ]] || fail 'custom selector/prefix candidate semantics changed'
[[ $(cat "$custom_prefix_file") == $'match-selected\nskip-selected' ]] || fail 'custom selector membership was narrowed or expanded'

# Include/exclude signals are still evaluated for prefix-matched candidates.
filter_json='{"data":[{"id":"match-text","task":"text-generation"},{"id":"match-block","task":"block"},{"id":"other-text","task":"text-generation"}]}'
filtered_prefix=$(printf '%s\n' "$filter_json" | profile_extract_model_candidates '.data[]' 'match' 'match|text-generation' 'block' "$prefix_membership_file") || fail 'prefix include/exclude extraction failed'
[[ $(cut -f1 <<<"$filtered_prefix") == 'match-text' ]] || fail 'prefix filtering changed include/exclude signal behavior'
[[ $(cat "$prefix_membership_file") == $'match-text\nmatch-block\nother-text' ]] || fail 'include/exclude filtering narrowed membership'

# Prefix comparison remains literal even when it contains glob metacharacters.
literal_prefix_json='{"data":[{"id":"literal.item"},{"id":"literalXitem"}]}'
literal_prefix=$(printf '%s\n' "$literal_prefix_json" | profile_extract_model_candidates '.data[]' 'literal.' | cut -f1) || fail 'literal prefix extraction failed'
[[ "$literal_prefix" == 'literal.item' ]] || fail 'prefix comparison treated a literal dot as a pattern'

# Plan membership stays broad while the plan display filter narrows imports.
plan_json='{"models":[{"slug":"gpt-plan-one","visibility":"list"},{"slug":"gpt-plan-hidden","visibility":"hidden"},{"slug":"gpt-plan-no-visibility"}]}'
plan_catalog_jq='.models[] | select(.visibility == "list")'
plan_membership_jq=$(profile_default_model_catalog_jq)
plan_records=$(printf '%s\n' "$plan_json" | profile_extract_model_records "$plan_catalog_jq") || fail 'plan record extraction failed'
plan_ids=$(printf '%s\n' "$plan_json" | profile_extract_model_ids "$plan_membership_jq") || fail 'plan ID extraction failed'
grep -Fq 'gpt-plan-one' <<<"$plan_records" || fail 'plan import missed the listed model'
! grep -Fq 'gpt-plan-hidden' <<<"$plan_records" || fail 'plan import included a hidden model'
! grep -Fq 'gpt-plan-no-visibility' <<<"$plan_records" || fail 'plan import included a model without visibility'
grep -Fq 'gpt-plan-one' <<<"$plan_ids" || fail 'plan membership missed the listed model'
grep -Fq 'gpt-plan-hidden' <<<"$plan_ids" || fail 'plan membership missed a manually added hidden model'
grep -Fq 'gpt-plan-no-visibility' <<<"$plan_ids" || fail 'plan membership missed a model without visibility'

# Custom jq membership uses the configured expression for both paths.
custom_json='{"payload":{"items":[{"name":"nested-a"},{"name":"nested-b"},{"id":42},"plain",null,{"foo":"bar"},{"id":""}]}}'
custom_ids=$(printf '%s\n' "$custom_json" | profile_extract_model_ids '.payload.items[]') || fail 'custom jq ID extraction failed'
custom_candidates=$(printf '%s\n' "$custom_json" | profile_extract_model_candidates '.payload.items[]') || fail 'custom jq candidate extraction failed'
[[ "$custom_ids" == "$(cut -f1 <<<"$custom_candidates")" ]] || fail 'custom jq ID-only output differs from candidate first column'
grep -Fxq 'nested-a' <<<"$custom_ids" || fail 'custom jq missed nested-a'
grep -Fxq 'nested-b' <<<"$custom_ids" || fail 'custom jq missed nested-b'
grep -Fxq '42' <<<"$custom_ids" || fail 'custom jq numeric id was not stringified'
grep -Fxq 'plain' <<<"$custom_ids" || fail 'custom jq string entry was not passed through'
custom_valid_json='{"payload":{"items":[{"id":false,"name":"false-fallback"},{"id":null,"model":"null-fallback"},{"id":0},"plain"]}}'
[[ $(printf '%s\n' "$custom_valid_json" | profile_model_catalog_has_custom_membership '.payload.items[]') == true ]] || fail 'custom membership rejected a valid fallback, numeric ID, or string row'
custom_empty_json='{"payload":{"items":[]}}'
[[ $(printf '%s\n' "$custom_empty_json" | profile_model_catalog_has_custom_membership '.payload.items[]') == true ]] || fail 'custom membership did not treat zero emissions as non-malformed'

# Embed-only exclusion follows the exact generateContent method, not task text.
embed_json='{"data":[{"id":"embed-alone","supportedGenerationMethods":["embedContent"],"api_format":"chat"},{"id":"embed-ui-method","supportedGenerationMethods":["embedContent"],"ui":{"supportedGenerationMethods":["generateContent"]},"api_format":"chat"},{"id":"embed-top-task","supportedGenerationMethods":["embedContent"],"task":"text-generation","api_format":"chat"},{"id":"embed-nested-task","supportedGenerationMethods":["embedContent"],"display":{"task":"text-generation"},"api_format":"chat"},{"id":"embed-tasks-array","supportedGenerationMethods":["embedContent"],"tasks":["text-generation"],"api_format":"chat"},{"id":"both-methods","supportedGenerationMethods":["embedContent","generateContent"],"api_format":"chat"},{"id":"both-with-task","supportedGenerationMethods":["embedContent","generateContent"],"task":"text-generation","api_format":"chat"},{"id":"embed-unrelated-task","supportedGenerationMethods":["embedContent"],"task":"summarization","api_format":"chat"},{"id":"embed-unrelated-type","supportedGenerationMethods":["embedContent"],"type":"text-generation","api_format":"chat"}]}'
embed_candidates=$(printf '%s\n' "$embed_json" | profile_extract_model_candidates '.data[]') || fail 'embed candidate extraction failed'
embed_records=$(printf '%s\n' "$embed_json" | profile_extract_model_records '.data[]') || fail 'embed record extraction failed'
# Candidates keep every row with a consistent 11-column layout.
for embed_id in embed-alone embed-ui-method embed-top-task embed-nested-task embed-tasks-array both-methods both-with-task embed-unrelated-task embed-unrelated-type; do
  grep -Fq "$embed_id" <<<"$embed_candidates" || fail "embed candidates missed $embed_id"
done
[[ $(awk -F'\t' 'NF != 11 { count++ } END { print count + 0 }' <<<"$embed_candidates") == 0 ]] || fail 'embed candidate layout is not 11 columns'
# Records keep only rows with the exact generateContent method.
for embed_id in both-methods both-with-task; do
  grep -Fq "$embed_id" <<<"$embed_records" || fail "embed records missed $embed_id"
done
for embed_id in embed-alone embed-ui-method embed-top-task embed-nested-task embed-tasks-array embed-unrelated-task embed-unrelated-type; do
  ! grep -Fq "$embed_id" <<<"$embed_records" || fail "embed records kept $embed_id without generateContent"
done
# The task label still marks text generation while the method flag stays exact.
echo "$embed_candidates" | awk -F'\t' '$1 == "embed-top-task" && $5 == "true" && $6 == "true" && $7 == "false" { found=1 } END { exit !found }' || fail 'top-level task text must not set the generateContent flag'
echo "$embed_candidates" | awk -F'\t' '$1 == "embed-ui-method" && $6 == "true" && $7 == "false" { found=1 } END { exit !found }' || fail 'nested UI method metadata must not set the generateContent flag'
echo "$embed_candidates" | awk -F'\t' '$1 == "embed-nested-task" && $5 == "true" && $6 == "true" && $7 == "false" { found=1 } END { exit !found }' || fail 'nested task text must not set the generateContent flag'
echo "$embed_candidates" | awk -F'\t' '$1 == "both-with-task" && $5 == "true" && $6 == "true" && $7 == "true" { found=1 } END { exit !found }' || fail 'both methods must set the generateContent flag'
echo "$embed_candidates" | awk -F'\t' '$1 == "embed-unrelated-type" && $6 == "true" && $7 == "false" { found=1 } END { exit !found }' || fail 'unrelated type text must not set the generateContent flag'

# Catalog eligibility follows provider declarations, not task prose: exact
# task identifiers, generation methods, output modalities and routes decide.
# Free-form phrases are unknown metadata (neither proof nor exclusion);
# sparse rows keep the infer path.
declared_json='{"data":[{"id":"ctl-exact-task","task":"text-generation"},{"id":"ctl-exact-tasks-array","tasks":["embedding generation","text-generation"]},{"id":"ctl-prose-unknown","task":"generate textual responses"},{"id":"emb-exact-image","task":"text-to-image"},{"id":"ctl-exact-mixed","tasks":["text-generation","text-to-image"]},{"id":"emb-exact-audio","task":"text-to-speech"},{"id":"ctl-speech-to-text","task":"speech-to-text","modalities":["audio"],"endpoints":["/v1/chat/completions"]}]}'
declared_records=$(printf '%s\n' "$declared_json" | profile_extract_model_records '.data[]') || fail 'declared evidence record extraction failed'
for declared_id in emb-exact-image emb-exact-audio; do
  ! grep -Fq "$declared_id" <<<"$declared_records" || fail "exact incompatible task kept $declared_id"
done
for declared_id in ctl-exact-task ctl-exact-tasks-array ctl-prose-unknown ctl-exact-mixed ctl-speech-to-text; do
  grep -Fq "$declared_id" <<<"$declared_records" || fail "declared evidence extraction dropped $declared_id"
done

# An embeddings-only route is explicit wire evidence, not missing metadata:
# it never auto-selects, while sparse metadata stays inferable and a mixed
# route list formats by its usable route.
route_only_json='{"data":[{"id":"route-only","task":"text-generation","endpoints":["/v1/embeddings"]},{"id":"sparse-route","task":"text-generation"},{"id":"mixed-route","task":"text-generation","endpoints":["/v1/embeddings","/v1/chat/completions"]},{"id":"chat-route","task":"text-generation","endpoints":["/v1/chat/completions"]}]}'
route_only_records=$(printf '%s\n' "$route_only_json" | profile_extract_model_records '.data[]') || fail 'route-only record extraction failed'
! grep -Fq "route-only" <<<"$route_only_records" || fail "embeddings-only route kept route-only as a candidate"
grep -Fq "sparse-route" <<<"$route_only_records" || fail "sparse route metadata dropped sparse-route"
grep -Fq "chat-route" <<<"$route_only_records" || fail "usable route dropped chat-route"
grep -Eq $'^mixed-route\tchat$' <<<"$route_only_records" || fail "mixed route did not format by its usable route"

backslash_json='{"data":[{"id":"slash\\name","api_format":"chat"}]}'
backslash_id='slash\name'
backslash_records=$(printf '%s\n' "$backslash_json" | profile_extract_model_records '.data[]') || fail 'backslash model ID extraction failed'
[[ "$backslash_records" == "$(printf '%s\tchat' "$backslash_id")" ]] || fail 'backslash model ID did not round-trip literally'

ok 'model refresh ID-only membership matches candidate semantics and keeps removals broad'
