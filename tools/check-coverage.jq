def nonnegative_integer:
  if type == "number" then isfinite and . >= 0 and . == floor else false end;

if length != 1 then
  error("expected one xccov JSON report")
else
  .[0]
end
| if type != "object" or (.targets | type) != "array" then
    error("expected xccov report with a targets array")
  else
    [.targets[] | objects | select(.name == "SnatchDash.app")]
  end
| if length != 1 then error("expected exactly one SnatchDash.app target") else .[0] end
| .coveredLines as $covered
| .executableLines as $total
| if ($covered | nonnegative_integer) and ($total | nonnegative_integer) and $total > 0 and $covered <= $total then
    "SnatchDash.app: \($covered)/\($total) lines (threshold 80%)" as $summary
    | if $covered * 100 >= $total * 80 then $summary else error($summary + ": below threshold") end
  else
    error("SnatchDash.app: invalid coveredLines or executableLines")
  end
