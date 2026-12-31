package ci

import (
	"github.com/pyrlyn/ci/pipeline"
	shared "github.com/pyrlyn/ci/steps"
)

// Order: the formatting check and go vet, then the Linux tests, then macOS; a failed job stops the rest.
// A pull request starts CI once, when it is opened or marked ready for review; drafts and later
// pushes start nothing. Comment `/ci` or `run ci` on the pull request to run it for the last commit
// (ci-command.yml); `manual-result` then copies the result to that commit.
workflows: ci: {
	name: "CI"
	on: {
		push: branches:      ["main"]
		pull_request: types: pipeline.#PullRequestTypes
		workflow_dispatch: null
	}
	permissions: contents: "read"

	// A pull request and the manual runs on its branch share a group, so a new run replaces the old one.
	concurrency: pipeline.#Concurrency & {"cancel-in-progress": "${{ github.ref != 'refs/heads/main' }}"}
	jobs: {
		workflows: pipeline.#Generated
		lint: {
			name:              "Lint"
			if:                pipeline.#NotDraft
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 15
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.1"
			}, {
				run: "zig build fmt-check"
			}, {
				run: "go -C frontend vet ./..."
			}]
		}
		linux: {
			name:              "Linux x86_64"
			needs:             ["workflows", "lint"]
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 30
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.1"
			}, {
				// For test/debug. macOS has LLDB.
				run: "sudo apt-get update && sudo apt-get install -y gdb"
			}, {
				run: "mise run ci"
			}]
		}
		macos: {
			name:              "macOS arm64"
			needs:             "linux"
			"runs-on":         "macos-15"
			"timeout-minutes": 30
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.1"
			}, {
				run: "mise run ci"
			}]
		}
		"manual-result": pipeline.#ManualResult & {needs: ["workflows", "lint", "linux", "macos"]}
	}
}
