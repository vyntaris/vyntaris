pragma Singleton
import Quickshell
import Quickshell.Io
import QtQuick
import qs.config

// The disk's password (system/disk-password): off, waiting for a restart, being encrypted, or on.
Singleton {
    id: root

    readonly property string tool: Quickshell.env("VYNTARIS_DISK_PASSWORD") || "/usr/lib/vyntaris/disk-password"
    property string state: ""
    property string reason: ""
    property int percent: 0
    property bool busy: false
    property string failure: ""
    // Shown once, right after it's made; only here, in memory
    property string key: ""
    property string qr: ""

    function refresh() { statusProc.running = true; }
    Process {
        id: statusProc
        command: [root.tool, "status"]
        stdout: StdioCollector {
            onStreamFinished: {
                let s = {};
                try { s = JSON.parse(text); } catch (e) { s = {}; }
                const was = root.state;
                root.state = s.state ?? "unsupported";
                root.percent = s.percent ?? 0;
                root.reason = s.reason ?? "";
                if (was === "working" && root.state === "on" && !Panels.app)
                    Quickshell.execDetached(["notify-send", "-a", Tr.t("Disk protection"), "-i", "security-high",
                        Tr.t("The disk is protected"), Tr.t("All of it is encrypted, and only your password or the recovery key opens it.")]);
            }
        }
    }
    Timer { running: root.state === "working"; repeat: true; interval: 5000; onTriggered: root.refresh() }

    function run(args, input) {
        if (busy) return;
        busy = true;
        failure = "";
        job.input = input;
        job.command = ["pkexec", tool].concat(args);
        job.running = true;
    }
    function turnOn(password) { run(["prepare", Quickshell.env("USER")], password); }
    function cancel() { forget(); run(["cancel"], ""); }
    function newKey(password) { run(["recovery"], password); }
    function forget() { key = ""; qr = ""; }
    Process {
        id: job
        property string input: ""
        stdinEnabled: true
        onStarted: { write(input + "\n"); input = ""; stdinEnabled = false; }
        stdout: StdioCollector { id: jobOut }
        stderr: StdioCollector { id: jobErr }
        onExited: code => {
            root.busy = false;
            job.stdinEnabled = true;
            const last = jobErr.text.trim().split("\n").pop();
            if (code === 0) {
                root.key = jobOut.text.trim();
                if (root.key) { qrProc.command = ["qrencode", "-t", "ASCII", "-m", "0", "-l", "M", root.key]; qrProc.running = true; }
            } else if (code !== 126 && code !== 127)
                root.failure = last === "wrong password" ? Tr.t("That isn't your password.") : Tr.t("That didn't work: ") + last;
            root.refresh();
        }
    }
    Process {
        id: qrProc
        stdout: StdioCollector { onStreamFinished: root.qr = text }
    }

    // After the account's password was changed: the disk's too, if it was the same (another person's isn't)
    function follow(current, password) {
        if (state !== "on") return;
        change.input = current + "\n" + password;
        change.running = true;
    }
    Process {
        id: change
        property string input: ""
        command: ["pkexec", root.tool + "-change"]
        stdinEnabled: true
        onStarted: { write(input + "\n"); input = ""; stdinEnabled = false; }
        onExited: code => {
            change.stdinEnabled = true;
            if (code !== 0)
                Quickshell.execDetached(["notify-send", "-a", Tr.t("Disk protection"), "-i", "dialog-warning",
                    Tr.t("The disk still has the old password"), Tr.t("Your new password logs you in; at the start the disk asks for the old one.")]);
        }
    }

    // Secure Boot, as the firmware says: on, off, or none on this computer
    property string secureBoot: ""
    Process {
        running: true
        command: ["sh", "-c", "od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null || echo none"]
        stdout: StdioCollector { onStreamFinished: { const v = text.trim(); root.secureBoot = v === "1" ? "on" : v === "0" ? "off" : "none"; } }
    }
    Component.onCompleted: refresh()
}
