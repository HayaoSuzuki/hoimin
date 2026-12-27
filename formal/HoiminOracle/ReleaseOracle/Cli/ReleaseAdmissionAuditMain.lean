import ReleaseOracle.ReleaseAdmissionModel

namespace ReleaseOracle.Cli.ReleaseAdmissionAuditMain

open ReleaseOracle.ReleaseAdmission

private def publication (tag : String) (draft : Lean.Json := .bool false)
    (prerelease : Lean.Json := .bool false) : Description := .decoded (Lean.Json.mkObj [
  ("tagName", .str tag), ("isDraft", draft), ("isPrerelease", prerelease)])

private structure Fixture where
  id : String
  version : String := "1.2.3"
  tag : String := "v1.2.3"
  description : Description := publication "v1.2.3"
  metadataText : Option String := none
  names : List String := supportingAssets "1.2.3" ++ platforms.map (stableWheel "1.2.3")

private def canonical : Fixture := { id := "canonical" }

private def withLinux (filename : String) : List String :=
  canonical.names.map (fun name => if name == stableWheel "1.2.3" .linux then filename else name)

private def preview : Fixture := {
  id := "preview", version := "1.2.3-dev.0", tag := "v1.2.3-dev.0",
  description := publication "v1.2.3-dev.0",
  names := supportingAssets "1.2.3-dev.0" ++ platforms.map (stableWheel "1.2.3.dev0")
}

private def compatibleLinux := "hoimin-1.2.3-py3-none-manylinux2014_x86_64.whl"

private def fixtures : List Fixture := [
  canonical,
  { preview with id := "preview_reordered_linux", names := preview.names.map (fun name =>
      if name == stableWheel "1.2.3.dev0" .linux then alternateLinuxWheel "1.2.3.dev0" else name) },
  { preview with id := "preview_single_linux_tag", names := preview.names.map (fun name =>
      if name == stableWheel "1.2.3.dev0" .linux then "hoimin-1.2.3.dev0-py3-none-manylinux2014_x86_64.whl" else name) },
  { canonical with id := "reordered_linux_tags", names := withLinux (alternateLinuxWheel "1.2.3") },
  { canonical with id := "both_linux_orders", names := canonical.names ++ [alternateLinuxWheel "1.2.3"] },
  { canonical with id := "two_linux_orders_missing_windows", names :=
      canonical.names.filter (· != stableWheel "1.2.3" .windows) ++ [alternateLinuxWheel "1.2.3"] },
  { canonical with id := "repeated_linux_tag", names := withLinux "hoimin-1.2.3-py3-none-manylinux2014_x86_64.manylinux2014_x86_64.whl" },
  { canonical with id := "third_linux_tag", names := withLinux "hoimin-1.2.3-py3-none-manylinux2014_x86_64.manylinux_2_17_x86_64.manylinux_2_28_x86_64.whl" },
  { canonical with id := "missing_linux_wheel", names := canonical.names.filter (· != stableWheel "1.2.3" .linux) },
  { canonical with id := "checksum_name_is_exempt", names := canonical.names ++ ["SHA256SUMS"] },
  { canonical with id := "missing_support_asset", names := canonical.names.drop 1 },
  { canonical with id := "unknown_nonwheel_asset", names := canonical.names ++ ["README.md"] },
  { canonical with id := "extra_unrecognized_wheel", names := canonical.names ++ ["hoimin-1.2.3-py3-none-any.whl"] },
  { canonical with id := "uppercase_extension_extra", names := canonical.names ++ ["new.WHL"] },
  { canonical with id := "alternate_manylinux_tag", names := withLinux compatibleLinux },
  { canonical with id := "manylinux_tag_with_hyphens", names := withLinux "hoimin-1.2.3-py3-none-manylinux-alt-x86_64.whl" },
  { canonical with id := "alternate_macos_tag", names := canonical.names.map (fun name =>
      name.replace "macosx_11_0_arm64" "macosx_12_0_arm64") },
  { canonical with id := "different_python_abi", names := canonical.names.map (fun name =>
      name.replace "py3-none-win_amd64" "cp314-cp314-win_amd64") },
  { canonical with id := "empty_python_tag", names := withLinux "hoimin-1.2.3--none-manylinux2014_x86_64.whl" },
  { canonical with id := "empty_abi_tag", names := withLinux "hoimin-1.2.3-py3--manylinux2014_x86_64.whl" },
  { canonical with id := "second_compatible_wheel", names := canonical.names ++ [compatibleLinux] },
  { canonical with
    id := "missing_windows_precedes_duplicate_linux"
    names := canonical.names.filter (· != stableWheel "1.2.3" .windows) ++ [compatibleLinux] },
  { canonical with id := "different_wheel_version", names := withLinux "hoimin-1.2.4-py3-none-manylinux2014_x86_64.whl" },
  preview,
  { preview with id := "preview_serial_leading_zero", version := "1.2.3-dev.00" },
  { canonical with id := "tag_leading_zero_precedes_json", tag := "v1.02.3", description := .undecodable },
  { canonical with id := "old_tag", description := publication "v1.2.2" },
  { canonical with id := "draft", description := publication "v1.2.3" (.bool true) },
  { canonical with
    id := "last_duplicate_draft_false"
    metadataText := some "{\"tagName\":\"v1.2.3\",\"isDraft\":true,\"isPrerelease\":false,\"isDraft\":false}" },
  { canonical with
    id := "last_duplicate_draft_true"
    description := publication "v1.2.3" (.bool true)
    metadataText := some "{\"tagName\":\"v1.2.3\",\"isDraft\":false,\"isPrerelease\":false,\"isDraft\":true}" },
  { canonical with id := "prerelease", description := publication "v1.2.3" (.bool false) (.bool true) },
  { canonical with id := "draft_numeric_zero", description := publication "v1.2.3" (Lean.toJson (0 : Nat)) },
  { canonical with id := "prerelease_false_string", description := publication "v1.2.3" (.bool false) (.str "false") },
  { canonical with id := "missing_flags", description := .decoded (Lean.Json.mkObj [("tagName", .str "v1.2.3")]) },
  { canonical with id := "invalid_json", description := .undecodable },
  { canonical with id := "non_object_json", description := .decoded (.arr #[]) }
]

private def descriptionJson : Description → String
  | .undecodable => "{malformed"
  | .decoded state => state.compress

private def assemblyJson (version : String) : Assembly → Lean.Json
  | .invalidVersion => Lean.Json.mkObj [("kind", .str "invalid_version")]
  | .wrongWheelCount platform => Lean.Json.mkObj [("kind", .str "wheel_count"), ("platform", .str (platformName platform))]
  | .unexpectedAssets => Lean.Json.mkObj [("kind", .str "unexpected_assets")]
  | .admitted wheels => Lean.Json.mkObj [("kind", .str "admitted"),
      ("wheels", Lean.toJson wheels), ("publishable", .bool (publishable version wheels))]

private def preparationJson : Preparation → Lean.Json
  | .invalidTag => Lean.Json.mkObj [("kind", .str "invalid_tag")]
  | .unreadableRelease => Lean.Json.mkObj [("kind", .str "invalid_json")]
  | .invalidReleaseShape => Lean.Json.mkObj [("kind", .str "non_object")]
  | .wrongRelease => Lean.Json.mkObj [("kind", .str "wrong_release")]
  | .wrongWheelInventory => Lean.Json.mkObj [("kind", .str "wrong_inventory")]
  | .admitted version wheels => Lean.Json.mkObj [("kind", .str "admitted"),
      ("version", .str version), ("wheels", Lean.toJson wheels)]

private def Fixture.json (fixture : Fixture) : Lean.Json := Lean.Json.mkObj [
  ("schema", Lean.toJson (1 : Nat)), ("mode", .str "internal-fixture"), ("id", .str fixture.id),
  ("version", .str fixture.version), ("tag", .str fixture.tag),
  ("metadata", .str (fixture.metadataText.getD (descriptionJson fixture.description))), ("names", Lean.toJson fixture.names),
  ("assembly", assemblyJson fixture.version (assemble fixture.version fixture.names)),
  ("pypi_posix", preparationJson (prepare fixture.tag fixture.description fixture.names true)),
  ("pypi_insensitive", preparationJson (prepare fixture.tag fixture.description fixture.names false))]

private def corpus := String.join (fixtures.map fun fixture => fixture.json.compress ++ "\n")

private def truthiness (fixture : Fixture) : Preparation :=
  let description := match fixture.description with
    | .decoded state =>
      match state.getObjVal? "isDraft" with
      | .ok value =>
        if value == Lean.toJson (0 : Nat) then publication fixture.tag else fixture.description
      | .error _ => fixture.description
    | other => other
  prepare fixture.tag description fixture.names

private def fixedOrder (fixture : Fixture) : Preparation :=
  match prepare fixture.tag fixture.description fixture.names with
  | .admitted version wheels =>
    if wheels.contains (alternateLinuxWheel version) then .wrongWheelInventory else .admitted version wheels
  | other => other

private def relaxedWheelTags (fixture : Fixture) : Preparation :=
  match prepare fixture.tag fixture.description fixture.names with
  | .wrongWheelInventory =>
    match tagVersion fixture.tag with
    | some version =>
      let names := discoveredWheels fixture.names true
      match selectWheels version names platforms with
      | .ok selected => if names.length == platforms.length then .admitted version selected else .wrongWheelInventory
      | .error _ => .wrongWheelInventory
    | none => .wrongWheelInventory
  | other => other

def main (args : List String) : IO UInt32 := do
  let args := match args with | "--" :: rest => rest | _ => args
  match args with
  | ["--output", path] =>
    IO.FS.writeFile path corpus
    return 0
  | ["--check", path] =>
    if (← IO.FS.readFile path) == corpus then return 0
    IO.eprintln s!"stale release admission corpus: {path}"
    return 1
  | ["--sensitivity"] =>
    let variants := [("fixed_linux_tag_order", fixedOrder), ("accept_false_like_flags", truthiness), ("use_assembly_wheel_tags_for_pypi", relaxedWheelTags)]
    for (name, evaluate) in variants do
      if let some witness := fixtures.find? (fun fixture => evaluate fixture != prepare fixture.tag fixture.description fixture.names) then
        IO.println s!"{name}: {witness.id}"
      else
        IO.eprintln s!"missed release admission variant: {name}"
        return 2
    return 0
  | _ =>
    IO.eprintln "usage: generate_release_admission --output PATH | --check PATH | --sensitivity"
    return 2

end ReleaseOracle.Cli.ReleaseAdmissionAuditMain

def main := ReleaseOracle.Cli.ReleaseAdmissionAuditMain.main
