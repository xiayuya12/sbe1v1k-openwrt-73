# S1 `CONFIG_MDIO_IPQ4019=m` static build result

Commit: `e2a3a2548c78d336ecdd09414adf34c2e63ef6c8`
Run: 50609097815 (build job failed at validation, compare-ab skipped)
Artifacts:

- images: `sbe1v1k-s1-mdio-module-probe-7.3.9-images` id 17359458979
- validation: `sbe1v1k-s1-mdio-module-validation` id 17359434165
- failure logs: `sbe1v1k-s1-mdio-module-probe-failure-logs` id 17360270899

Result: FAIL:2 INFO:12 PASS:96 WARN:1 (dtc warnings).

## Config assertion passed

- `CONFIG_MDIO_IPQ4019=m`
- The actual S1 kernel .config differs from the checked-in 4ea6c15 diag
  baseline exactly at `CONFIG_MDIO_IPQ4019: diag=y -> s1=m`; no other drift.
- `drivers/net/mdio/mdio-ipq4019.ko` was built.

## Module packaging assertion failed

- No kmod FILES entry installs `mdio-ipq4019.ko`; staged rootfs has no
  `lib/modules/7.3.9/mdio-ipq4019.ko`.
- No installed APK package owns the module.
- Therefore autoload/dependency/load-order cannot be considered normal:
  a pure `=y -> =m` change builds the .ko in the kernel build tree but the
  runtime image loses the built-in driver and never ships the module.

This is a static artifact failure, not a hardware result. S1 images must not
be treated as a valid functional experiment. S2 is not triggered: S1 did not
reach a valid on-device probe-order test.

Minimal follow-up candidate S1b (not applied here): keep the same single
logical change (serialize MDIO after pinctrl/hog) but package the generated
module with an automatic/loadable kmod in the same change; then re-run the
same static assertions before any hardware test. Adding that packaging is a
second code change and was intentionally not slipped into S1.
