# Docker's default profile from moby/profiles, seccomp/default.json,
# 9ee3204f0d0cfa19ca2c6a7b0fcf5a2b353954ae (Apache 2.0, see LICENSE).
# Chromium creates its own user, PID and network namespaces for the sandbox.
# Match only those namespace flags, leaving unrelated clone flags alone.
require "json"

profile = JSON.parse(File.read(File.join(__dir__, "default.json")))
user = 0x10000000
pid  = 0x20000000
net  = 0x40000000
{
  "clone" => [user, pid, pid | net, user | pid | net],
  "unshare" => [user, pid, net]
}.each do |call, flags|
  flags.each do |flag|
    profile["syscalls"] << {
      names: [call], action: "SCMP_ACT_ALLOW",
      args: [{ index: 0, op: "SCMP_CMP_MASKED_EQ", value: 0x7e020000, valueTwo: flag }]
    }
  end
end

puts JSON.generate(profile)
