import Lean.Data.Json

/- Preflight before either validator opens checksums or inspects wheel contents. -/
namespace ReleaseOracle.ReleaseAdmission

inductive Platform | windows | linux | macos
  deriving DecidableEq, Repr

def platforms : List Platform := [.windows, .linux, .macos]

def platformName : Platform → String
  | .windows => "windows-x86_64"
  | .linux => "linux-x86_64"
  | .macos => "macos-aarch64"

def publishedTag : Platform → String
  | .windows => "win_amd64"
  | .linux => "manylinux_2_17_x86_64.manylinux2014_x86_64"
  | .macos => "macosx_11_0_arm64"

def decimalComponent (value : String) : Bool :=
  match value.toList with
  | [] => false
  | first :: rest => first.isDigit && (first != '0' || rest.isEmpty) && rest.all Char.isDigit

def stableVersion (value : String) : Bool :=
  match value.splitOn "." with
  | [major, minor, patch] => [major, minor, patch].all decimalComponent
  | _ => false

def packagingVersion (version : String) : Option String :=
  match version.splitOn "-dev." with
  | [stable] => if stableVersion stable then some stable else none
  | [stable, serial] =>
    if stableVersion stable && decimalComponent serial then some (stable ++ ".dev" ++ serial) else none
  | _ => none

def tagVersion (tag : String) : Option String := do
  let stripped ← tag.dropPrefix? "v"
  let version := stripped.toString
  if stableVersion version then some version else none

def stableWheel (version : String) (p : Platform) : String :=
  s!"hoimin-{version}-py3-none-{publishedTag p}.whl"

private def startsAndEnds (value start finish : String) : Bool :=
  let chars := value.toList
  start.toList.isPrefixOf chars && finish.toList.isSuffixOf (chars.drop start.toList.length) &&
    !(chars.contains '/')

def compatiblePlatform (p : Platform) (tag : String) : Bool :=
  match p with
  | .windows => tag == publishedTag p
  | .linux => startsAndEnds tag "manylinux" "x86_64"
  | .macos => startsAndEnds tag "macosx_" "arm64"

def compatibleWheel (version : String) (platform : Platform) (name : String) : Bool :=
  match name.dropPrefix? ("hoimin-" ++ version ++ "-") with
  | none => false
  | some start =>
    match start.dropSuffix? ".whl" with
    | none => false
    | some body =>
      match body.toString.splitOn "-" with
      | pythonTag :: abiTag :: segment :: rest =>
        !pythonTag.isEmpty && !abiTag.isEmpty &&
          compatiblePlatform platform (String.intercalate "-" (segment :: rest))
      | _ => false

def supportingAssets (version : String) : List String :=
  platforms.flatMap fun platform =>
    let base := s!"hoimin-v{version}-{platformName platform}"
    [base ++ (if platform == .windows then ".zip" else ".tar.gz"),
      base ++ "-standalone.cdx.json", base ++ "-wheel.cdx.json"]

def sameInventory (left right : List String) : Bool :=
  left.all right.contains && right.all left.contains

inductive Assembly
  | invalidVersion
  | wrongWheelCount (platform : Platform)
  | unexpectedAssets
  | admitted (wheels : List String)
  deriving DecidableEq, Repr

def selectWheels (version : String) (names : List String) : List Platform → Except Platform (List String)
  | [] => .ok []
  | platform :: rest =>
    match names.filter (compatibleWheel version platform) with
    | [wheel] => (selectWheels version names rest).map (wheel :: ·)
    | _ => .error platform

def assemble (version : String) (names : List String) : Assembly :=
  match packagingVersion version with
  | none => .invalidVersion
  | some pythonVersion =>
    match selectWheels pythonVersion names platforms with
    | .error platform => .wrongWheelCount platform
    | .ok wheels =>
      if sameInventory (names.filter (· != "SHA256SUMS")) (supportingAssets version ++ wheels) then
        .admitted wheels
      else .unexpectedAssets

inductive Description | undecodable | decoded (state : Lean.Json)

inductive Preparation
  | invalidTag
  | unreadableRelease
  | invalidReleaseShape
  | wrongRelease
  | wrongWheelInventory
  | admitted (version : String) (wheels : List String)
  deriving DecidableEq, Repr

def exactStringField (state : Lean.Json) (key value : String) : Bool :=
  match state.getObjVal? key with
  | .ok (.str observed) => observed == value
  | _ => false

def exactFalseField (state : Lean.Json) (key : String) : Bool :=
  match state.getObjVal? key with
  | .ok (.bool false) => true
  | _ => false

def matchingRelease (tag : String) (state : Lean.Json) : Bool :=
  exactStringField state "tagName" tag && exactFalseField state "isDraft" && exactFalseField state "isPrerelease"

def discoveredWheels (names : List String) (caseSensitive : Bool) : List String :=
  (names.filter (fun name => (if caseSensitive then name else name.toLower).endsWith ".whl")).mergeSort (· ≤ ·)

/-- Tag order may differ across builds. Admission preserves the observed name. -/
def alternateLinuxWheel (version : String) : String :=
  s!"hoimin-{version}-py3-none-manylinux2014_x86_64.manylinux_2_17_x86_64.whl"

def publishedWheel (version : String) (platform : Platform) (name : String) : Bool :=
  name == stableWheel version platform ||
    (platform == .linux && name == alternateLinuxWheel version)

def oneOfEachWheel (version : String) (wheels : List String) : Bool :=
  wheels.length == platforms.length &&
    platforms.all (fun platform => (wheels.filter (publishedWheel version platform)).length == 1)

/-- Before installing a preview or stable manifest, require the same platform
    inventory as publication, with the version produced by packaging. -/
def publishable (version : String) (wheels : List String) : Bool :=
  match packagingVersion version with
  | some packaged => oneOfEachWheel packaged wheels
  | none => false

def prepare (tag : String) (description : Description) (names : List String)
    (caseSensitive := true) : Preparation :=
  match tagVersion tag with
  | none => .invalidTag
  | some version =>
    match description with
    | .undecodable => .unreadableRelease
    | .decoded (.obj fields) =>
      if matchingRelease tag (.obj fields) then
        let wheels := discoveredWheels names caseSensitive
        if oneOfEachWheel version wheels then .admitted version wheels else .wrongWheelInventory
      else .wrongRelease
    | .decoded _ => .invalidReleaseShape

/-- With matching release metadata, publication of the same stable wheel names
    cannot fail the inventory check after the assembly gate has passed. -/
theorem publishable_stable_wheels_pass_preparation (tag version : String) (fields : Std.TreeMap.Raw String Lean.Json compare)
    (names : List String) (sensitive : Bool) (valid : tagVersion tag = some version)
    (packaged : packagingVersion version = some version)
    (published : matchingRelease tag (.obj fields) = true)
    (approved : publishable version (discoveredWheels names sensitive) = true) :
    prepare tag (.decoded (.obj fields)) names sensitive =
      .admitted version (discoveredWheels names sensitive) := by
  simp [publishable, packaged] at approved
  simp [prepare, valid, published, approved]

theorem invalid_tag_precedes_metadata_read (tag : String) (description : Description) (names : List String)
    (sensitive : Bool) (invalid : tagVersion tag = none) :
    prepare tag description names sensitive = .invalidTag := by
  simp [prepare, invalid]

theorem admitted_requires_release_and_inventory (tag : String) (state : Lean.Json) (names wheels : List String)
    (sensitive : Bool) (version : String)
    (admitted : prepare tag (.decoded state) names sensitive = .admitted version wheels) :
    tagVersion tag = some version ∧ matchingRelease tag state = true ∧
      wheels = discoveredWheels names sensitive ∧ oneOfEachWheel version wheels = true := by
  cases found : tagVersion tag with
  | none => simp [prepare, found] at admitted
  | some parsed =>
    cases state <;> simp [prepare, found] at admitted
    rename_i fields
    by_cases releaseOK : matchingRelease tag (.obj fields)
    · by_cases wheelOK : oneOfEachWheel parsed (discoveredWheels names sensitive)
      · simp [releaseOK, wheelOK] at admitted
        rcases admitted with ⟨rfl, rfl⟩
        exact ⟨rfl, releaseOK, rfl, wheelOK⟩
      · simp [releaseOK, wheelOK] at admitted
    · simp [releaseOK] at admitted

theorem admission_requires_one_wheel_for_each_platform (version : String) (wheels : List String)
    (admitted : oneOfEachWheel version wheels = true) :
    wheels.length = platforms.length ∧ ∀ p ∈ platforms, (wheels.filter (publishedWheel version p)).length = 1 := by
  simpa [oneOfEachWheel, List.all_eq_true] using admitted

theorem exact_false_requires_a_json_boolean (state : Lean.Json) (key : String)
    (accepted : exactFalseField state key = true) : state.getObjVal? key = .ok (.bool false) := by
  unfold exactFalseField at accepted
  split at accepted
  · assumption
  · contradiction

theorem admitted_linux_name_is_unique (version : String) (wheels : List String)
    (admitted : oneOfEachWheel version wheels = true) (a b : String)
    (ha : a ∈ wheels) (hb : b ∈ wheels)
    (pa : publishedWheel version .linux a = true) (pb : publishedWheel version .linux b = true) :
    a = b := by
  obtain ⟨only, h⟩ := List.length_eq_one_iff.mp
    ((admission_requires_one_wheel_for_each_platform version wheels admitted).2 .linux (by decide))
  have ma := List.mem_filter.mpr ⟨ha, pa⟩
  have mb := List.mem_filter.mpr ⟨hb, pb⟩
  rw [h] at ma mb
  simp_all

theorem published_platform_tag_is_compatible (platform : Platform) :
    compatiblePlatform platform (publishedTag platform) = true := by
  cases platform <;> decide

theorem assembly_admission_requires_exact_inventory (version : String) (names wheels : List String)
    (admitted : assemble version names = .admitted wheels) :
    ∃ pythonVersion, packagingVersion version = some pythonVersion ∧
      selectWheels pythonVersion names platforms = .ok wheels ∧
      sameInventory (names.filter (· != "SHA256SUMS")) (supportingAssets version ++ wheels) = true := by
  cases parsed : packagingVersion version with
  | none => simp [assemble, parsed] at admitted
  | some pythonVersion =>
    cases selected : selectWheels pythonVersion names platforms with
    | error platform => simp [assemble, parsed, selected] at admitted
    | ok selectedWheels =>
      by_cases inventory : sameInventory (names.filter (· != "SHA256SUMS")) (supportingAssets version ++ selectedWheels)
      · simp [assemble, parsed, selected, inventory] at admitted
        subst wheels
        exact ⟨pythonVersion, rfl, selected, inventory⟩
      · simp [assemble, parsed, selected, inventory] at admitted

theorem selected_inventory_is_singleton_per_platform (version : String) (names : List String)
    (targets : List Platform) (wheels : List String) (selected : selectWheels version names targets = .ok wheels) :
    ∀ platform ∈ targets, (names.filter (compatibleWheel version platform)).length = 1 := by
  induction targets generalizing wheels with
  | nil => simp
  | cons current rest ih =>
    cases candidates : names.filter (compatibleWheel version current) with
    | nil => simp [selectWheels, candidates] at selected
    | cons first remaining =>
      cases remaining with
      | cons second extra => simp [selectWheels, candidates] at selected
      | nil =>
        cases later : selectWheels version names rest with
        | error rejected => simp [selectWheels, candidates, later, Except.map] at selected
        | ok other =>
          intro platform present
          rcases List.mem_cons.mp present with rfl | inRest
          · simp [candidates]
          · exact ih other later platform inRest

end ReleaseOracle.ReleaseAdmission
