namespace HoiminOracle.DiskMonitorQueue

inductive Command where
  | sample (request : Nat) (receiverOpen : Bool)
  | stop
  deriving DecidableEq

inductive Dispatch where
  | idle
  | scan (request : Nat) (remaining : List Command)
  | stopped
  deriving DecidableEq

def nextScan : List Command → Dispatch
  | [] => .idle
  | .stop :: _ => .stopped
  | .sample request true :: remaining => .scan request remaining
  | .sample _ false :: remaining => nextScan remaining

theorem dispatch_admits_only_open_receivers_before_stop (commands : List Command)
    (request : Nat) (remaining : List Command)
    (selected : nextScan commands = .scan request remaining) :
    ∃ skipped : List Nat,
      commands = skipped.map (fun id => Command.sample id false) ++
        (.sample request true :: remaining) := by
  induction commands with
  | nil => simp [nextScan] at selected
  | cons command tail ih =>
      cases command with
      | stop => simp [nextScan] at selected
      | sample id openReceiver =>
          cases openReceiver with
          | false =>
              obtain ⟨skipped, matched⟩ := ih (by simpa [nextScan] using selected)
              exact ⟨id :: skipped, by simp [matched]⟩
          | true =>
              simp [nextScan] at selected
              obtain ⟨rfl, rfl⟩ := selected
              exact ⟨[], rfl⟩

theorem stop_discards_the_suffix_after_any_canceled_prefix (skipped : List Nat)
    (tail : List Command) :
    nextScan (skipped.map (fun id => Command.sample id false) ++ .stop :: tail) = .stopped := by
  induction skipped with
  | nil => rfl
  | cons id rest ih => exact ih

structure Completion where
  published : Option Nat
  reply : Option (Option Nat)

def completeScan (published verdict : Option Nat) (receiverOpen : Bool) : Completion :=
  let stop := published.or verdict
  ⟨stop, if receiverOpen then some stop else none⟩

theorem active_cancellation_preserves_publication (published verdict : Option Nat) :
    (completeScan published verdict false).published =
      (completeScan published verdict true).published := rfl

theorem a_healthy_scan_replies_with_the_previous_stop (failure : Nat) :
    (completeScan (some failure) none true).reply = some (some failure) := rfl

example : nextScan [.sample 0 false, .sample 1 true, .stop, .sample 2 true] =
    .scan 1 [.stop, .sample 2 true] := by decide

end HoiminOracle.DiskMonitorQueue
