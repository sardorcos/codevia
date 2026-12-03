# Ответ в Resolution Center (черновик для 1.3.0)

Текст на английском, для отправки в App Store Connect → Codevia Pocket → App Review → Resolution Center, ответом на отказ 1.2.0 (Guideline 5.6). Отправляется один раз, вместе с отправкой 1.3.0 на проверку.

---

Hello App Review team,

Thank you for reviewing Codevia Pocket. We take Guideline 5.6 seriously and never intended to hide anything. We have audited the whole app and submitted version 1.3.0, which addresses everything we found.

What we found and changed:

1. Test-only code. Our automated tests used URL parameters and an internal handle to inspect the app. They could not be reached in the App Store app, but they were present in the binary. They are now removed from App Store builds entirely, and our build pipeline fails if they ever reappear.

2. Downloads of Python packages. Packages that are not bundled were downloaded automatically when the user's code imported them. Now nothing is downloaded until the user agrees in a dialog that names each package and its source (Settings → Python packages: Ask / Always / Never, default Ask). The packages run only inside the app's sandbox and never change the app's features.

3. Features that need an account. In 1.2.0 our notes said that GitHub sign-in needs the reviewer's own account, so those features could not be tried. Version 1.3.0 comes with demo access (a GitHub token limited to one demo repository and a Neocities demo key) and exact steps for every feature in the review notes.

4. Undocumented interactions. Every gesture and keyboard shortcut is now listed in Settings → Gestures and keyboard shortcuts, and settings that used to appear only in some situations are always visible.

5. Our submission history. We withdrew 1.1.0 from review and resubmitted the same version record as 1.2.0 a few hours later, with substantial changes made through the App Store Connect API. We understand this may have looked unusual. It was an attempt to ship our latest work faster, not to influence the review. From now on we will only submit a version after the previous one is decided.

Everything in the app is visible from the first launch. Nothing depends on feature flags, remote configuration, region, date or hidden gestures. All code the app runs is written or imported by the user, is visible and editable, and runs locally in the app's sandbox.

The review notes list every feature with the exact path to it. We are happy to answer any question or provide anything else you need.

Kind regards,
Codevia Pocket
