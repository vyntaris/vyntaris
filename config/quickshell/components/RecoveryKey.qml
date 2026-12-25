import QtQuick
import QtQuick.Layouts
import qs.config

// The disk's recovery key: a QR code for the phone's camera, and the letters. `rows` is qrencode's ASCII.
RowLayout {
    id: root
    property string key: ""
    property string qr: ""
    readonly property var rows: qr.split("\n").filter(l => l.length).map(l => l.replace(/##/g, "1").replace(/  /g, "0"))
    readonly property var groups: key.split("-")
    spacing: Theme.space20

    Rectangle {
        visible: root.rows.length > 0
        implicitWidth: 148
        implicitHeight: 148
        radius: Theme.r(10)
        color: "#ffffff"
        Canvas {
            anchors.centerIn: parent
            readonly property int cells: root.rows.length
            readonly property int cell: Math.max(1, Math.floor(128 / Math.max(1, cells)))
            property var rows: root.rows
            width: cells * cell
            height: cells * cell
            onRowsChanged: requestPaint()
            onPaint: {
                const c = getContext("2d");
                c.reset();
                c.fillStyle = "#000000";
                rows.forEach((r, y) => { for (let x = 0; x < r.length; x++) if (r[x] === "1") c.fillRect(x * cell, y * cell, cell, cell); });
            }
        }
    }
    ColumnLayout {
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        spacing: Theme.space8
        Label { font.weight: Font.DemiBold; text: Tr.t("Recovery key") }
        Label {
            mono: true
            font.pixelSize: Theme.fontSizeLarge
            text: root.groups.slice(0, 4).join("-") + (root.groups.length > 4 ? "-\n" + root.groups.slice(4).join("-") : "")
        }
        Label {
            Layout.fillWidth: true
            wrapMode: Text.Wrap
            color: Theme.subtext0
            text: Tr.t("Photograph it or write it down, and keep it away from this computer. It opens the disk if you forget the password; type it with the dashes. It isn't shown again.")
        }
    }
}
