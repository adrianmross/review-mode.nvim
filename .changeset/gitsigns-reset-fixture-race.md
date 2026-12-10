---
release: none
---

Fix a flaky fixture: the gitsigns reset-on-stop check read the second
change_base call overall, which the merge-base lookup can make before stop.
It now judges the calls stop makes, and that nothing sets the base after.
No plugin behaviour change.
