pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import Notas
import "."
import "HoverIntent.js" as HoverIntent

// Barra flotante superior derecha de acciones sobre imagen (Zoom In + Copiar imagen).
// Reutilizada en BlockImage, BlockHtml, BlockList y TableCellView tanto en modo normal como preview.
Item {
    id: root

    property bool available: true
    property bool hoveredOutside: false
    property bool showZoomButton: true
    property string localPath: ""
    property Item targetImageItem: null
    property Item triggerItem: parent
    property Item boundsItem: null
    property bool copiedRecently: false
    property bool _isDestroyed: false
    property real _exitX: 0
    property real _exitY: 0

    signal zoomRequested()

    readonly property real parentW: parent ? parent.width : 0
    readonly property real parentH: parent ? parent.height : 0
    readonly property real outsideGap: 10
    readonly property real neededOutsideW: actionRow.implicitWidth + outsideGap + 6
    readonly property real rightRoom: {
        if (!parent || !root.boundsItem) return 9999;
        var pt = parent.mapToItem(root.boundsItem, parent.width, 0);
        return Math.max(0, root.boundsItem.width - pt.x);
    }
    readonly property bool wantsOutside: (parentW > 0 && parentW < (actionRow.implicitWidth + 24)) || (parentH > 0 && parentH < 44)
    readonly property bool placeOutside: wantsOutside && (rightRoom >= neededOutsideW)

    readonly property bool isZoomHovered: root.showZoomButton && (zoomMa.containsMouse || zoomHover.hovered)
    readonly property bool isCopyHovered: copyMa.containsMouse || btnHover.hovered
    readonly property bool isButtonHovered: isCopyHovered || isZoomHovered || bridgeHover.hovered || hoverGraceTimer.running
    readonly property bool isShowing: available && (hoveredOutside || isButtonHovered || copiedRecently)

    onHoveredOutsideChanged: {
        if (!hoveredOutside && placeOutside) {
            hoverGraceTimer.restart();
        }
    }

    // Seguimiento del punto de salida dentro de triggerItem para construir el triángulo seguro
    HoverHandler {
        parent: root.triggerItem
        enabled: root.available && root.placeOutside && root.triggerItem !== null
        onPointChanged: {
            if (hovered && point && point.position) {
                root._exitX = point.position.x;
                root._exitY = point.position.y;
            }
        }
    }

    Timer {
        id: hoverGraceTimer
        interval: 220
        repeat: false
    }

    // Zona puente + corredor vertical seguro que cubre la separación entre imagen y botones
    Item {
        id: safeBridge
        visible: root.available && root.placeOutside && root.isShowing
        x: -6
        y: -10
        width: actionRow.implicitWidth + root.outsideGap + 18
        height: root.height + 20
        z: -1

        HoverHandler {
            id: bridgeHover
            enabled: safeBridge.visible
            onPointChanged: {
                if (!hovered || !point || !point.position || !root.triggerItem) return;
                var ptInTrigger = safeBridge.mapToItem(root.triggerItem, point.position.x, point.position.y);
                var btnPos = actionRow.mapToItem(root.triggerItem, 0, 0);
                var targetRect = {
                    x: btnPos.x,
                    y: btnPos.y,
                    width: actionRow.implicitWidth,
                    height: actionRow.height
                };
                if (HoverIntent.isMovingTowardTarget(ptInTrigger.x, ptInTrigger.y, root._exitX, root._exitY, targetRect, "right", 10)) {
                    hoverGraceTimer.restart();
                }
            }
            onHoveredChanged: {
                if (!hovered && root.placeOutside) {
                    hoverGraceTimer.restart();
                }
            }
        }
    }

    anchors.top: parent ? parent.top : undefined
    anchors.right: parent ? (placeOutside ? undefined : parent.right) : undefined
    anchors.left: parent ? (placeOutside ? parent.right : undefined) : undefined
    anchors.margins: 8
    anchors.topMargin: placeOutside ? Math.max(0, Math.min(8, Math.round((parentH - height) / 2))) : 8
    anchors.rightMargin: 8
    anchors.leftMargin: 0

    width: actionRow.implicitWidth + (placeOutside ? outsideGap : 0)
    height: placeOutside ? 20 : 22
    visible: available && opacity > 0.0
    opacity: isShowing ? 1.0 : 0.0

    Behavior on opacity {
        enabled: Theme.animationsEnabled && !GamemodeService.gamemodeActive
        NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
    }

    Component.onDestruction: {
        _isDestroyed = true;
    }

    Timer {
        id: copiedTimer
        interval: 1600
        repeat: false
        onTriggered: {
            if (!root._isDestroyed) root.copiedRecently = false;
        }
    }

    function _pointInside(item, fromItem, lx, ly) {
        if (!item || !item.visible || !fromItem) return false;
        var pt = fromItem.mapToItem(item, lx, ly);
        return pt.x >= 0 && pt.x <= item.width && pt.y >= 0 && pt.y <= item.height;
    }

    function actionAtPoint(fromItem, lx, ly) {
        if (!visible || opacity <= 0.0 || !fromItem) return "";
        if (root.showZoomButton && _pointInside(zoomBtn, fromItem, lx, ly)) return "zoom";
        if (_pointInside(copyBtn, fromItem, lx, ly)) return "copy";
        return "";
    }

    function containsPointIn(fromItem, lx, ly) {
        return actionAtPoint(fromItem, lx, ly) !== "";
    }

    function _markCopied() {
        if (root._isDestroyed) return;
        root.copiedRecently = true;
        copiedTimer.restart();
    }

    function triggerZoom() {
        if (root._isDestroyed || !root.showZoomButton) return;
        root.zoomRequested();
    }

    function triggerCopy() {
        if (root._isDestroyed || typeof Sys === "undefined") return;
        var lp = (root.localPath || "").trim();
        if (lp !== "" && typeof Sys.copyImageToClipboard === "function") {
            if (Sys.copyImageToClipboard(lp)) {
                root._markCopied();
                return;
            }
        }
        if (root.targetImageItem && typeof root.targetImageItem.grabToImage === "function"
                && typeof Sys.copyImageDataToClipboard === "function") {
            root.targetImageItem.grabToImage(function(result) {
                if (!root || root._isDestroyed || !result || !result.image) return;
                if (Sys.copyImageDataToClipboard(result.image)) {
                    root._markCopied();
                }
            });
        }
    }

    Row {
        id: actionRow
        x: root.placeOutside ? root.outsideGap : 0
        height: root.height
        anchors.verticalCenter: parent.verticalCenter
        spacing: root.placeOutside ? 4 : 4

        // Botón sólo-icono de Zoom In a la izquierda de Copiar
        Rectangle {
            id: zoomBtn
            visible: root.showZoomButton
            width: root.placeOutside ? 22 : 24
            height: root.placeOutside ? 20 : 22
            radius: root.placeOutside ? 5 : 6
            color: root.placeOutside
                ? (root.isZoomHovered
                    ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.22)
                    : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.06))
                : Qt.rgba(
                    Theme.background.r,
                    Theme.background.g,
                    Theme.background.b,
                    root.isZoomHovered ? 0.90 : 0.74
                )
            border.width: root.placeOutside ? 0 : 1
            border.color: root.placeOutside
                ? "transparent"
                : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, root.isZoomHovered ? 0.24 : 0.14)

            Image {
                anchors.centerIn: parent
                width: root.placeOutside ? 12 : 13
                height: root.placeOutside ? 12 : 13
                source: Theme.tintedIcon(
                    "zoom-in.svg",
                    root.placeOutside
                        ? (root.isZoomHovered ? Theme.accent : Theme.muted)
                        : (root.isZoomHovered ? Theme.text : Theme.muted)
                )
                sourceSize: Qt.size(13, 13)
            }

            HoverHandler {
                id: zoomHover
                enabled: root.available && zoomBtn.visible
            }

            MouseArea {
                id: zoomMa
                anchors.fill: parent
                enabled: root.available && root.visible && zoomBtn.visible
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onExited: if (root.placeOutside) hoverGraceTimer.restart()
                onClicked: (mouse) => {
                    mouse.accepted = true;
                    root.triggerZoom();
                }
            }
        }

        // Botón de Copiar imagen directa al portapapeles
        Rectangle {
            id: copyBtn
            width: copyRow.implicitWidth + (root.placeOutside ? 10 : 12)
            height: root.placeOutside ? 20 : 22
            radius: root.placeOutside ? 5 : 6
            color: root.placeOutside
                ? (root.copiedRecently
                    ? Qt.rgba(Theme.success.r, Theme.success.g, Theme.success.b, 0.18)
                    : (root.isCopyHovered
                        ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.22)
                        : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, 0.06)))
                : Qt.rgba(
                    Theme.background.r,
                    Theme.background.g,
                    Theme.background.b,
                    root.isCopyHovered ? 0.90 : 0.74
                )
            border.width: root.placeOutside ? 0 : 1
            border.color: root.placeOutside
                ? "transparent"
                : (root.copiedRecently
                    ? Qt.rgba(Theme.success.r, Theme.success.g, Theme.success.b, 0.55)
                    : Qt.rgba(Theme.text.r, Theme.text.g, Theme.text.b, root.isCopyHovered ? 0.24 : 0.14))

            RowLayout {
                id: copyRow
                anchors.centerIn: parent
                spacing: 4

                Image {
                    Layout.preferredWidth: 12
                    Layout.preferredHeight: 12
                    source: Theme.tintedIcon(
                        root.copiedRecently ? "check.svg" : "content-copy.svg",
                        root.copiedRecently
                            ? Theme.success
                            : (root.placeOutside
                                ? (root.isCopyHovered ? Theme.accent : Theme.muted)
                                : (root.isCopyHovered ? Theme.text : Theme.muted))
                    )
                    sourceSize: Qt.size(12, 12)
                }

                Text {
                    text: root.copiedRecently
                        ? I18n.t("notes.editor.copied", "Copiado")
                        : I18n.t("notes.editor.copy", "Copiar")
                    color: root.copiedRecently
                        ? Theme.success
                        : (root.placeOutside
                            ? (root.isCopyHovered ? Theme.accent : Theme.muted)
                            : (root.isCopyHovered ? Theme.text : Theme.muted))
                    font.family: Theme.fontFamily
                    font.pixelSize: EditorMetrics.fs(Theme.fontSizeCaption - 1)
                }
            }

            HoverHandler {
                id: btnHover
                enabled: root.available
            }

            MouseArea {
                id: copyMa
                anchors.fill: parent
                enabled: root.available && root.visible
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onExited: if (root.placeOutside) hoverGraceTimer.restart()
                onClicked: (mouse) => {
                    mouse.accepted = true;
                    root.triggerCopy();
                }
            }
        }
    }
}
