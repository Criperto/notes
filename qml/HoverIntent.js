.pragma library

// HoverIntent.js — Geometría pura para zonas seguras de hover (safe aim-triangle
// y corredor puente) entre un trigger y botones/menús flotantes cercanos.
// Sin `.import` para compatibilidad directa con tests/run.js (Node vm).

function _crossSign(px, py, ax, ay, bx, by) {
    return (px - bx) * (ay - by) - (ax - bx) * (py - by);
}

function pointInTriangle(px, py, ax, ay, bx, by, cx, cy, eps) {
    var tol = (typeof eps === "number" && eps >= 0) ? eps : 1.0;
    var d1 = _crossSign(px, py, ax, ay, bx, by);
    var d2 = _crossSign(px, py, bx, by, cx, cy);
    var d3 = _crossSign(px, py, cx, cy, ax, ay);

    var hasNeg = (d1 < -tol) || (d2 < -tol) || (d3 < -tol);
    var hasPos = (d1 > tol) || (d2 > tol) || (d3 > tol);
    return !(hasNeg && hasPos);
}

function pointInRect(px, py, rect, pad) {
    if (!rect) return false;
    var p = (typeof pad === "number" && pad >= 0) ? pad : 0;
    return px >= (rect.x - p) && px <= (rect.x + rect.width + p)
        && py >= (rect.y - p) && py <= (rect.y + rect.height + p);
}

function pointInCorridor(px, py, aRect, bRect, pad) {
    if (!aRect || !bRect) return false;
    var p = (typeof pad === "number" && pad >= 0) ? pad : 6;
    var left = Math.min(aRect.x + aRect.width, bRect.x + bRect.width);
    var right = Math.max(aRect.x, bRect.x);
    if (right < left) {
        // Superpuestos horizontalmente: banda de unión X
        left = Math.min(aRect.x, bRect.x);
        right = Math.max(aRect.x + aRect.width, bRect.x + bRect.width);
    }
    var top = Math.min(aRect.y, bRect.y);
    var bottom = Math.max(aRect.y + aRect.height, bRect.y + bRect.height);

    // Restringir altura al máximo razonable del objetivo si los objetos son muy altos
    var tTop = bRect.y;
    var tBottom = bRect.y + bRect.height;
    var cTop = Math.max(top, tTop - p * 2);
    var cBottom = Math.min(bottom, tBottom + p * 2);

    return px >= (left - p) && px <= (right + p)
        && py >= (cTop - p) && py <= (cBottom + p);
}

// Construye un triángulo seguro entre el punto de salida (exitX, exitY) en el
// trigger y los dos vértices externos/enfrentados de targetRect según `side`:
//   side = "right"  → target está a la derecha del trigger
//   side = "left"   → target está a la izquierda del trigger
//   side = "top"    → target está arriba del trigger
//   side = "bottom" → target está abajo del trigger
function isMovingTowardTarget(px, py, exitX, exitY, targetRect, side, pad) {
    if (!targetRect) return false;
    if (typeof px !== "number" || typeof py !== "number") return false;
    if (typeof exitX !== "number" || typeof exitY !== "number") return false;
    var p = (typeof pad === "number" && pad >= 0) ? pad : 8;

    if (pointInRect(px, py, targetRect, p)) return true;

    var tx = targetRect.x;
    var ty = targetRect.y;
    var tw = targetRect.width;
    var th = targetRect.height;

    var bx, by, cx, cy;
    if (side === "left") {
        bx = tx + tw + p;
        by = ty - p;
        cx = tx + tw + p;
        cy = ty + th + p;
    } else if (side === "top") {
        bx = tx - p;
        by = ty + th + p;
        cx = tx + tw + p;
        cy = ty + th + p;
    } else if (side === "bottom") {
        bx = tx - p;
        by = ty - p;
        cx = tx + tw + p;
        cy = ty - p;
    } else {
        // default: "right"
        bx = tx - p;
        by = ty - p;
        cx = tx - p;
        cy = ty + th + p;
    }

    return pointInTriangle(px, py, exitX, exitY, bx, by, cx, cy, 1.5);
}
