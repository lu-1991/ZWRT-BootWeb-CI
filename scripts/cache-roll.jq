# 输入：gh cache list -R <repo> --limit 200 --json id,key,createdAt
# 输出：TSV（id<TAB>key）—— 每个缓存族只保留 createdAt 最新的一条，其余为待删项。
#
# 本仓库（build.yml 的 Compute cache keys）缓存族划分：
#   zwrt-tool-<ref>-<commit>                 -> 去掉末尾短提交号
#   zwrt-ccache-<ref>-<run_id>-a<attempt>    -> 去掉末尾 run/attempt
#   zwrt-dl-<ref>-<YYWW>                     -> 去掉末尾周号
#   zwrt-<ref>-<commit>-final / -early       -> 旧版兼容缓存，归入 zwrt-<ref>
# 其余 key 按原样分组。
def family:
  if startswith("zwrt-tool-") then
    sub("-[0-9a-f]{7,40}$"; "")
  elif startswith("zwrt-ccache-") then
    sub("-[0-9]+-a[0-9]+$"; "")
  elif startswith("zwrt-dl-") then
    sub("-[0-9]{6}$"; "")
  elif (startswith("zwrt-") and test("-[0-9a-f]{7,40}-(final|early)$")) then
    sub("-[0-9a-f]{7,40}-(final|early)$"; "")
  else
    .
  end;

sort_by(.createdAt)
| reverse
| group_by(.key | family)
| map(
    sort_by(.createdAt)
    | reverse
    | .[1:][]
    | [.id, .key]
    | @tsv
  )
| .[]
