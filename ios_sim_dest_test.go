package branchdam

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// scripts/ios-sim-dest.sh picks the simulator `make ios-test` and the Darwin
// branch of `make test` run the XCTests on. It reads SIMCTL_LIST_FILE in
// place of `xcrun simctl list devices available`, so it runs on Linux too.
func TestIOSSimDestScript(t *testing.T) {
	const runtimeHint = "Install an iOS Simulator runtime in Xcode (Settings -> Components)"
	cases := []struct {
		name     string
		fixture  string
		wantOut  string
		wantExit int
	}{
		{"newest runtime, booted iPhone", "newest-booted.txt", "id=33333333-3333-3333-3333-333333333333", 0},
		{"newest runtime, nothing booted", "newest-none-booted.txt", "id=22222222-2222-2222-2222-222222222222", 0},
		{"no iPhone (iPad, watch, vision only)", "no-iphone.txt", "", 1},
		{"empty listing", "empty.txt", "", 1},
		// Real simctl output ends each device line with a trailing space, which
		// the trailing-whitespace hook strips from committed fixtures, so this
		// case writes its listing at run time.
		{"device lines with trailing space", "", "id=33333333-3333-3333-3333-333333333333", 0},
	}
	trailingSpaceListing := "== Devices == \n" +
		"-- iOS 26.2 -- \n" +
		"    iPhone 17 (22222222-2222-2222-2222-222222222222) (Shutdown) \n" +
		"    iPhone 17 Pro (33333333-3333-3333-3333-333333333333) (Booted) \n"
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			listFile := filepath.Join("testdata", "simctl", tc.fixture)
			if tc.fixture == "" {
				listFile = filepath.Join(t.TempDir(), "simctl.txt")
				if err := os.WriteFile(listFile, []byte(trailingSpaceListing), 0o600); err != nil {
					t.Fatalf("write listing: %v", err)
				}
			}
			cmd := exec.Command("sh", "scripts/ios-sim-dest.sh")
			cmd.Env = append(cmd.Environ(), "SIMCTL_LIST_FILE="+listFile)
			var stdout, stderr bytes.Buffer
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			err := cmd.Run()

			exit := 0
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				exit = exitErr.ExitCode()
			} else if err != nil {
				t.Fatalf("run script: %v", err)
			}
			if exit != tc.wantExit {
				t.Fatalf("exit = %d, want %d (stderr: %q)", exit, tc.wantExit, stderr.String())
			}
			if got := strings.TrimSpace(stdout.String()); got != tc.wantOut {
				t.Fatalf("stdout = %q, want %q", got, tc.wantOut)
			}
			if tc.wantExit != 0 && !strings.Contains(stderr.String(), runtimeHint) {
				t.Fatalf("stderr = %q, want the runtime hint %q", stderr.String(), runtimeHint)
			}
		})
	}
}

func TestIOSUnitTestsHookUsesSimulatorResolver(t *testing.T) {
	config, err := os.ReadFile(".pre-commit-config.yaml")
	if err != nil {
		t.Fatal(err)
	}
	for _, legacy := range []string{"iPhone 16", "showdestinations"} {
		if bytes.Contains(config, []byte(legacy)) {
			t.Errorf(".pre-commit-config.yaml contains legacy simulator lookup %q", legacy)
		}
	}

	// Limit the lookup to the hook's entry, including folded YAML lines.
	_, hook, found := strings.Cut(string(config), "\n      - id: ios-unit-tests\n")
	if !found {
		t.Fatal("ios-unit-tests hook is missing")
	}
	hook, _, _ = strings.Cut(hook, "\n      - id:")
	_, entry, found := strings.Cut(hook, "\n        entry:")
	entry, _, _ = strings.Cut(entry, "\n        language:")
	if !found {
		t.Fatal("ios-unit-tests entry is missing")
	}
	for _, required := range []string{
		`dest="${IOS_DEST:-}"`,
		`dest=$(./scripts/ios-sim-dest.sh) || exit 1`,
		`-destination "$dest"`,
	} {
		if !strings.Contains(entry, required) {
			t.Errorf("ios-unit-tests entry must contain %q", required)
		}
	}
	if strings.Contains(entry, "platform=iOS Simulator,name=") {
		t.Error("ios-unit-tests entry must not hard-code a simulator name")
	}
}
