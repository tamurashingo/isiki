;; [計器] アプリの中核(pager-run / inspect-run)の JIT 被覆と 1 反復あたりの確保。
;; make test-qemu-app-jit-alloc から走る(監査ビルド専用)。
;; 宣言は docs/investigation/perf-jit-coverage.predictions.md
(load "test/lisp/test_framework.lisp")
(isiki-test-load "test/lisp/app_jit_alloc.lisp")
(isiki-test-report)
(close *isiki-test-stream*)
