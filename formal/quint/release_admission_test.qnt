module ReleaseAdmissionTest {
  import ReleaseAdmission.* from "./release_admission"

  action finishAssembly = assemble.then(assemble).then(assemble).then(assemble).then(assemble)
  action finishPreparation = prepare.then(prepare).then(prepare)

  run bothAcceptTheStableInventoryTest = init.then(begin(normal)).then(assemble).then(prepare)
    .then(assemble).then(prepare).then(assemble).then(prepare).then(assemble).then(assemble)
    .expect(s.assemblyResult == Admitted and s.preparationResult == Admitted and Safety)

  run bothAcceptReorderedTagsTest = init.then(begin({ ...normal, wheels: goodWheels.replaceAt(1, reordered) }))
    .then(finishAssembly).then(finishPreparation)
    .expect(s.assemblyResult == Admitted and s.preparationResult == Admitted and Safety)

  run twoLinuxOrdersCannotFillThreeSlotsTest = init.then(begin({ ...normal, wheels: goodWheels.replaceAt(2, reordered) }))
    .then(assemble).then(assemble).then(assemble).then(finishPreparation)
    .expect(s.assemblyResult == BadPlatformCount(Linux) and s.preparationResult == WrongWheelInventory and Safety)

  run compatibleWheelIsNotTheExactPublishedWheelTest = init.then(begin(alias))
    .then(finishAssembly).then(finishPreparation)
    .expect(s.assemblyResult == Admitted and s.preparationResult == WrongWheelInventory and Safety)

  run falseLikeJsonCannotSelectPublishedReleaseTest = init.then(begin(falseLike))
    .then(prepare).then(prepare).expect(s.preparationResult == WrongRelease and Safety)

  run invalidTagPrecedesParsingTest = init.then(begin({ ...normal, tag: InvalidTag, release: MalformedJson }))
    .then(prepare).expect(s.preparationResult == InvalidReleaseTag and Safety)

  run secondCompatibleWheelIsRejectedTest = init.then(begin(repeated))
    .then(assemble).then(assemble).then(assemble).then(finishPreparation)
    .expect(s.assemblyResult == BadPlatformCount(Linux) and s.preparationResult == WrongWheelInventory and Safety)

  run previewAdmitsReorderedLinuxTagsTest = init.then(begin({ ...preview,
    wheels: preview.wheels.replaceAt(1, { ...reordered, version: Preview }) }))
    .then(finishAssembly).expect(publishable(s.input) and Safety)

  run previewRejectsCompatibleOnlyBeforeManifestTest = init.then(begin({ ...preview,
    wheels: preview.wheels.replaceAt(1, { platform: Linux, kind: CompatibleOnly, version: Preview }) }))
    .then(finishAssembly).expect(s.assemblyResult == Admitted and not(publishable(s.input)) and Safety)

  run previewAssemblyDoesNotRequireStableTagTest = init.then(begin(preview)).then(finishAssembly)
    .then(prepare).expect(s.assemblyResult == Admitted and s.preparationResult == InvalidReleaseTag and Safety)

  run posixGlobIgnoresUppercaseExtensionTest = init.then(begin(uppercaseExtra)).then(finishAssembly)
    .then(finishPreparation).expect(s.assemblyResult == UnexpectedAssets and s.preparationResult == Admitted and Safety)

  run caseInsensitiveGlobFindsUppercaseExtensionTest = init.then(begin({ ...uppercaseExtra, caseSensitive: false }))
    .then(finishPreparation).expect(s.preparationResult == WrongWheelInventory and Safety)
}
