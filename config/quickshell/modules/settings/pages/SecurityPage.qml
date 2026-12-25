import QtQuick
import QtQuick.Layouts
import qs.config
import qs.components
import qs.services

SettingsPage {
    id: page
    pageId: "security"

    onVisibleChanged: if (visible) DiskPassword.refresh(); else { DiskPassword.forget(); box.close(); }
    readonly property string disk: DiskPassword.state

    Label {
        visible: DiskPassword.failure !== ""
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        color: Theme.error
        text: DiskPassword.failure
    }

    SettingsSection { text: Tr.t("Disk") }
    SettingsRow {
        title: Tr.t("Protect the disk with your password")
        RowLayout {
            spacing: Theme.space12
            Caption {
                visible: text !== ""
                text: page.disk === "working" ? DiskPassword.percent + "%" : page.disk === "on" ? Tr.t("On")
                    : page.disk === "waiting" ? Tr.t("At the next start") : page.disk === "unsupported" ? Tr.t("Not on this computer") : ""
            }
            Spinner { visible: DiskPassword.busy }
            Switch {
                visible: page.disk === "off" || page.disk === "waiting"
                enabled: !DiskPassword.busy
                checked: page.disk === "waiting" || box.asks === "on"
                onToggled: on => {
                    if (page.disk === "waiting") DiskPassword.cancel();
                    else if (box.asks === "on") box.close();
                    else box.open("on");
                }
            }
        }
    }
    SettingsRow {
        visible: page.disk === "on"
        title: Tr.t("Recovery key")
        Button { text: Tr.t("Make a new one"); active: !DiskPassword.busy; onClicked: box.open("key") }
    }
    Label {
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        color: Theme.subtext0
        text: page.disk === "on" ? Tr.t("Whoever takes this computer can't read what's on it. The password is asked for at every start, and logs you in too.")
            : page.disk === "working" ? Tr.t("The disk is being encrypted. Use the computer as always; it can be turned off too, and goes on after the next start. It doesn't go to sleep until it's done.")
            : page.disk === "waiting" ? Tr.t("Restart, and type your password when it's asked for. Then the disk is encrypted while you use the computer. Enter without a password leaves it for another time.")
            : page.disk === "unsupported" ? Tr.t("Not on this computer: ") + DiskPassword.reason
            : Tr.t("For a computer that can be lost or stolen: without your password nobody can read your files, not even with the disk in another computer. It's asked for at every start, and logs you in too.")
    }
    ColumnLayout {
        id: box
        property string asks: ""
        function open(what) { DiskPassword.forget(); pw.text = ""; asks = what; pw.input.forceActiveFocus(); }
        function close() { asks = ""; pw.text = ""; }
        function go() {
            if (!pw.text || DiskPassword.busy) return;
            if (asks === "on") DiskPassword.turnOn(pw.text); else DiskPassword.newKey(pw.text);
            close();
        }
        visible: asks !== ""
        Layout.fillWidth: true
        spacing: Theme.space8
        Label {
            Layout.fillWidth: true
            visible: box.asks === "on"
            wrapMode: Text.Wrap
            color: Theme.warning
            text: Tr.t("Back up what matters first. Without the password and the recovery key nobody can bring the files back, and turning it off again means installing Vyntaris anew.")
        }
        Label {
            Layout.fillWidth: true
            visible: box.asks === "key"
            wrapMode: Text.Wrap
            color: Theme.subtext0
            text: Tr.t("The old recovery key stops working.")
        }
        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.space8
            Field { id: pw; Layout.fillWidth: true; secret: true; canReveal: true; placeholder: Tr.t("Your password"); onCommitted: box.go() }
            Button { text: Tr.t("Cancel"); onClicked: box.close() }
            Button { primary: true; active: pw.text !== ""; text: Tr.t("Continue"); onClicked: box.go() }
        }
        Caption {
            visible: box.asks === "on" && pw.text !== "" && pw.text.length < 8
            color: Theme.warning
            text: Tr.t("A short password is quick to guess: 8 characters or more protect the disk better. Change it in Users.")
        }
    }
    RecoveryKey {
        visible: DiskPassword.key !== ""
        Layout.fillWidth: true
        Layout.topMargin: Theme.space8
        key: DiskPassword.key
        qr: DiskPassword.qr
    }
    RowLayout {
        visible: page.disk === "waiting"
        spacing: Theme.space10
        Button { primary: true; icon: "power"; text: Tr.t("Restart now"); active: !DiskPassword.busy; onClicked: Leaving.run("reboot", Config.power.reboot) }
    }
    Progress { visible: page.disk === "working"; Layout.fillWidth: true; value: DiskPassword.percent / 100 }

    SettingsSection { text: Tr.t("Starting the computer") }
    SettingsRow {
        visible: DiskPassword.secureBoot !== "none"
        title: Tr.t("Secure Boot")
        RowLayout {
            spacing: Theme.space12
            Caption { text: DiskPassword.secureBoot === "on" ? Tr.t("On") : Tr.t("Off") }
            Button {
                visible: DiskPassword.secureBoot === "off"
                text: Tr.t("Set up")
                onClicked: Config.runInTerminal("vyntaris-secure-boot; " + Config.enterToClose())
            }
        }
    }
    Label {
        Layout.fillWidth: true
        wrapMode: Text.Wrap
        color: Theme.subtext0
        text: DiskPassword.secureBoot === "none" ? Tr.t("This computer has no Secure Boot.")
            : Tr.t("The computer starts only systems signed with a key it knows, so nobody can plant a changed one that steals the disk's password.")
    }
}
