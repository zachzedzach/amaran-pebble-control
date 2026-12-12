import Foundation
import Network

final class AmaranRemoteHTTPServer {
    @MainActor static let shared = AmaranRemoteHTTPServer()
    private var listener: NWListener?
    @MainActor private weak var controller: BluetoothController?
    @MainActor private var remoteCommandTail: Task<Void, Never>?
    @MainActor private var mbrRevision: UInt64 = 0
    @MainActor private var lastMBRValues: (Double, Double)?

    private enum RemoteChange: Sendable {
        case brightness(Double)
        case kelvin(Double)
        case nudgeBrightness(Double)
        case nudgeKelvin(Double)
        case power(Bool)
    }

    @MainActor func start(controller: BluetoothController) {
        guard listener == nil else { return }
        self.controller = controller
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: 6082)!)
            let server = try NWListener(using: params)
            server.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global(qos: .userInitiated))
                self?.receive(on: connection, data: Data())
            }
            server.stateUpdateHandler = { state in
                if case .failed(let error) = state { NSLog("Amaran remote server failed: %@", error.localizedDescription) }
                if case .ready = state { NSLog("Amaran remote server listening on localhost:6082") }
            }
            listener = server
            server.start(queue: .global(qos: .utility))
        } catch {
            NSLog("Could not start Amaran remote server: %@", error.localizedDescription)
        }
    }

    private func receive(on connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            var accumulated = data
            if let chunk { accumulated.append(chunk) }
            if error != nil || complete {
                self?.respond(connection, status: 400, type: "text/plain", body: "Bad request")
                return
            }
            guard let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) else {
                self?.receive(on: connection, data: accumulated)
                return
            }
            let header = String(decoding: accumulated[..<headerEnd.lowerBound], as: UTF8.self)
            let bodyStart = headerEnd.upperBound
            let lengthLine = header.components(separatedBy: "\r\n").first ?? ""
            let contentLength = header.components(separatedBy: "\r\n")
                .first(where: { $0.lowercased().hasPrefix("content-length:") })
                .flatMap { Int($0.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "0") } ?? 0
            guard contentLength <= 4096 else {
                self?.respond(connection, status: 413, type: "text/plain", body: "Too large")
                return
            }
            guard accumulated.count - accumulated.distance(from: accumulated.startIndex, to: bodyStart) >= contentLength else {
                self?.receive(on: connection, data: accumulated)
                return
            }
            let body = Data(accumulated[bodyStart..<accumulated.index(bodyStart, offsetBy: contentLength)])
            Task { @MainActor [weak self] in self?.handle(connection, line: lengthLine, headers: header, body: body) }
        }
    }

    @MainActor private func handle(_ connection: NWConnection, line: String, headers: String, body: Data) {
        guard let controller else { respond(connection, status: 503, type: "text/plain", body: "Controller unavailable"); return }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { respond(connection, status: 400, type: "text/plain", body: "Bad request"); return }
        let method = String(parts[0])
        var path = String(parts[1]).components(separatedBy: "?").first ?? "/"
        if path == "/amaran" { path = "/" }
        else if path.hasPrefix("/amaran/") { path = String(path.dropFirst("/amaran".count)) }
        if method == "GET" && (path == "/" || path == "/amaran" || path == "/amaran/") {
            respond(connection, status: 200, type: "text/html; charset=utf-8", body: Self.page)
        } else if method == "GET" && path == "/manifest.json" {
            respond(connection, status: 200, type: "application/manifest+json", body: Self.manifest)
        } else if method == "GET" && path == "/api/state" {
            let state: [String: Any] = ["brightness": controller.brightness, "kelvin": controller.kelvin,
                                        "mbr": mbrSnapshot(controller),
                                        "connected": controller.isMeshConnected, "power": controller.isPowerOn,
                                        "status": controller.meshStatus,
                                        "fixtureReport": controller.fixtureReportedState as Any? ?? NSNull(),
                                        "sunriseEnabled": controller.sunriseEnabled, "sunsetEnabled": controller.sunsetEnabled]
            respondJSON(connection, status: 200, object: state)
        } else if method == "GET" && (path == "/api/schedule/config" || path == "/api/schedule/config/sunset") {
            let name = path.hasSuffix("/sunset") ? "sunset" : "sunrise"
            guard let config = controller.scheduleConfiguration(name: name) else {
                respondJSON(connection, status: 500, object: ["error": "schedule unavailable"]); return
            }
            respondJSON(connection, status: 200, object: config)
        } else if method == "POST" && path == "/api/schedule/config" {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let name = object["name"] as? String,
                  controller.updateScheduleConfiguration(name: name, object: object),
                  let config = controller.scheduleConfiguration(name: name) else {
                respondJSON(connection, status: 400, object: ["error": "invalid schedule configuration"]); return
            }
            respondJSON(connection, status: 200, object: config)
        } else if method == "POST" && path == "/api/schedule" {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let name = object["name"] as? String, let enabled = object["enabled"] as? Bool else {
                respondJSON(connection, status: 400, object: ["error": "invalid schedule request"]); return
            }
            if name == "sunrise" { controller.sunriseEnabled = enabled }
            else if name == "sunset" { controller.sunsetEnabled = enabled }
            else { respondJSON(connection, status: 400, object: ["error": "invalid schedule"]); return }
            respondJSON(connection, status: 200, object: ["sunriseEnabled": controller.sunriseEnabled, "sunsetEnabled": controller.sunsetEnabled])
        } else if method == "POST" && (path == "/api/brightness" || path == "/api/cct" || path == "/api/nudge" || path == "/api/power") {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { respondJSON(connection, status: 400, object: ["error": "invalid json"]); return }
            let change: RemoteChange
            if path == "/api/power" {
                guard let on = object["on"] as? Bool else { respondJSON(connection, status: 400, object: ["error": "missing power state"]); return }
                change = .power(on)
            } else if path == "/api/nudge" {
                let axis = object["axis"] as? String ?? ""
                let delta = min(500.0, max(-500.0, object["delta"] as? Double ?? 0))
                if axis == "brightness" { change = .nudgeBrightness(delta) }
                else if axis == "cct" { change = .nudgeKelvin(delta) }
                else { respondJSON(connection, status: 400, object: ["error": "invalid axis"]); return }
            } else if path == "/api/brightness" {
                guard let value = object["value"] as? Double else { respondJSON(connection, status: 400, object: ["error": "missing value"]); return }
                change = .brightness(min(100, max(0, value)))
            } else {
                guard let value = object["value"] as? Double else { respondJSON(connection, status: 400, object: ["error": "missing value"]); return }
                change = .kelvin(min(6500, max(2700, value)))
            }
            enqueueRemoteChange(change, connection: connection)
            return
        } else {
            respond(connection, status: 404, type: "text/plain", body: "Not found")
        }
    }

    @MainActor private func mbrSnapshot(_ controller: BluetoothController) -> [String: Any] {
        let brightness = controller.brightness
        let kelvin = controller.kelvin
        if lastMBRValues?.0 != brightness || lastMBRValues?.1 != kelvin {
            mbrRevision &+= 1
            lastMBRValues = (brightness, kelvin)
        }
        return ["brightness": brightness, "kelvin": kelvin, "revision": mbrRevision]
    }

    @MainActor private func enqueueRemoteChange(_ change: RemoteChange, connection: NWConnection) {
        let previous = remoteCommandTail
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard let controller = self.controller else {
                self.respondJSON(connection, status: 503, object: ["error": "controller unavailable"])
                return
            }
            guard controller.isMeshConnected else {
                self.respondJSON(connection, status: 503, object: ["error": "mesh relay disconnected"])
                return
            }
            var brightness = controller.brightness
            var kelvin = controller.kelvin
            switch change {
            case .power(let on):
                let submitted = await controller.sendRemotePower(on)
                if submitted {
                    self.respondJSON(connection, status: 200, object: ["ok": true, "connected": controller.isMeshConnected,
                                                                          "power": controller.isPowerOn, "mbr": self.mbrSnapshot(controller)])
                } else {
                    self.respondJSON(connection, status: 503, object: ["error": "power command not submitted"])
                }
                return
            case .brightness(let value): brightness = value
            case .kelvin(let value): kelvin = value
            case .nudgeBrightness(let delta): brightness = min(100, max(0, brightness + delta))
            case .nudgeKelvin(let delta): kelvin = min(6500, max(2700, kelvin + delta))
            }
            let submitted = await controller.sendRemoteCCT(brightness: brightness, kelvin: kelvin)
            if submitted {
                let response: [String: Any] = ["ok": true, "fixture_acknowledged": false,
                                               "connected": controller.isMeshConnected,
                                               "mbr": self.mbrSnapshot(controller)]
                self.respondJSON(connection, status: 200, object: response)
            } else {
                self.respondJSON(connection, status: 503, object: ["error": "bluetooth write not submitted"])
            }
        }
        remoteCommandTail = task
    }

    private func respondJSON(_ connection: NWConnection, status: Int, object: [String: Any]) {
        let json = (try? JSONSerialization.data(withJSONObject: object)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        respond(connection, status: status, type: "application/json", body: json)
    }

    private func respond(_ connection: NWConnection, status: Int, type: String, body: String) {
        let data = Data(body.utf8)
        let reason = status == 200 ? "OK" : (status == 403 ? "Forbidden" : (status == 404 ? "Not Found" : (status == 503 ? "Service Unavailable" : "Bad Request")))
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static let manifest = ##"{"name":"Light","short_name":"Light","start_url":"/amaran/?homescreen=1","scope":"/amaran/","display":"standalone","background_color":"#f0efeb","theme_color":"#f0efeb","icons":[]}"##
    private static let page = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="theme-color" content="#f0efeb" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#29313d" media="(prefers-color-scheme: dark)">
<link rel="manifest" href="/amaran/manifest.json">
<title>Light</title>
<style>
:root{color-scheme:light dark;font-family:-apple-system,BlinkMacSystemFont,sans-serif;--page:#f0efeb;--surface:#f7f6f2;--track:#d7d5ce;--ink:#22252a;--muted:#626a76;--marker:#fff;--line:rgba(27,31,39,.14);--warm:#f3c847;--warm-rgb:243,200,71;--cool:#9fc5ec;--cool-rgb:159,197,236;--hit-height:50dvh;background:var(--page);color:var(--ink)}
@media(prefers-color-scheme:dark){:root{--page:#29313d;--surface:#343d4a;--track:#4b5564;--ink:#f3f5f8;--muted:#c2cad5;--marker:#f7f8fa;--line:rgba(255,255,255,.14)}}
*{box-sizing:border-box}
html,body{width:100%;height:100%;margin:0;overflow:hidden;overscroll-behavior:none}
body{height:100dvh;background:var(--page)}
#controls{position:relative;display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:1px;width:100%;height:100dvh;padding:max(8px,env(safe-area-inset-top)) 8px 62px;background:var(--page)}
.control{position:relative;min-width:0;overflow:hidden;touch-action:none;user-select:none;-webkit-user-select:none;background:var(--surface);border-right:1px solid var(--line)}
.control:last-of-type{border-right:0}
.control[data-kind="cct"]{--accent:var(--cool);--accent-rgb:var(--cool-rgb)}
.control[data-kind="brightness"]{--accent:var(--warm);--accent-rgb:var(--warm-rgb)}
.readout{position:absolute;z-index:2;top:16px;left:0;right:0;pointer-events:none;text-align:center}
.label{color:var(--ink);font-size:18px;line-height:1.2;font-weight:600;letter-spacing:-.02em}
#power-toggle{position:absolute;z-index:3;top:16px;left:8px;width:calc(50% - 8.5px);display:flex;flex-direction:column;align-items:center;gap:5px;padding:0;border:0;background:transparent;color:var(--ink);font:inherit;cursor:pointer}
#watt-readout{color:var(--muted);font-size:13px;line-height:1.2;font-variant-numeric:tabular-nums}
.rail{position:absolute;left:50%;top:51%;width:min(78%,340px);height:75%;transform:translate(-50%,-50%);overflow:hidden;border:1px solid var(--line);border-radius:2px;background:var(--track)}
.control[data-kind="cct"] .rail{background:linear-gradient(to top,#eca675 0%,#f1cba7 24%,#f4f0e9 51%,#d6e2ef 76%,#8fb7df 100%)}
.fill{position:absolute;left:0;right:0;bottom:0;height:50%;border-radius:0;background:var(--light-fill,var(--warm));pointer-events:none;transition:height .12s linear,opacity .12s linear}
.control[data-kind="cct"] .fill{display:none}
.thumb-hit{position:absolute;z-index:1;left:0;right:0;height:var(--hit-height);display:block;touch-action:none}
.thumb{position:absolute;left:0;right:0;top:calc(50% - 2px);height:4px;transform:none;border:0;border-radius:0;background:var(--marker);box-shadow:0 1px 4px rgba(0,0,0,.36);transition:opacity .14s linear}
.control[data-kind="brightness"] .thumb{display:none}
#controls[data-power="off"] .control[data-kind="brightness"] .fill{opacity:.28}
#controls[data-power="off"] .control[data-kind="cct"] .thumb{opacity:.45}
#solar-controls{position:fixed;z-index:4;left:50%;bottom:max(8px,env(safe-area-inset-bottom));transform:translateX(-50%);display:flex;gap:8px}
.solar-toggle{display:grid;place-items:center;width:44px;height:44px;padding:0;border:1px solid var(--line);border-radius:2px;background:var(--surface);color:var(--muted);cursor:pointer}
.solar-toggle[aria-pressed="true"]{color:var(--ink);border-color:rgba(243,200,71,.8);background:color-mix(in srgb,var(--surface) 82%,var(--warm) 18%)}
.solar-toggle svg{width:22px;height:22px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:square;stroke-linejoin:miter}
.solar-toggle:disabled,#power-toggle:disabled{opacity:.55}
#failure[hidden]{display:none}
#failure:not([hidden]){position:fixed;z-index:6;top:max(12px,env(safe-area-inset-top));left:50%;transform:translateX(-50%);display:flex;align-items:center;gap:9px;max-width:calc(100vw - 24px);padding:10px 13px;border:1px solid #bd4d4d;border-radius:2px;background:#fce8e5;color:#6c2020;font-size:14px;font-weight:600;box-shadow:0 3px 14px rgba(0,0,0,.16);white-space:nowrap}
#failure-mark{display:grid;place-items:center;width:19px;height:19px;flex:0 0 19px;border:1px solid currentColor;border-radius:50%;font-size:13px;line-height:1}
@media(prefers-color-scheme:dark){#failure:not([hidden]){background:#512d32;color:#fff0f0;border-color:#b85258}}
@media(max-height:500px){.readout,#power-toggle{top:10px}.label{font-size:16px}.rail{height:70%}#controls{padding-bottom:54px}.solar-toggle{width:40px;height:40px}}
@media(prefers-reduced-motion:reduce){.fill,.thumb{transition:none}}
</style>
</head>
<body>
<main id="controls" aria-label="Light controls" data-power="off">
<button id="power-toggle" type="button" aria-label="Toggle light power" aria-pressed="false"><span class="label">Light</span><output id="watt-readout" aria-label="Estimated lamp output; this is not measured power input">≈0 W</output></button>
<section class="control" data-kind="brightness" data-path="brightness" data-min="0" data-max="100" data-step="1" role="slider" tabindex="0" aria-label="Light" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0">
<div class="rail"><div class="fill"></div></div><div class="thumb-hit"><div class="thumb"></div></div>
</section>
<section class="control" data-kind="cct" data-path="cct" data-min="2700" data-max="6500" data-step="50" role="slider" tabindex="0" aria-label="Color" aria-valuemin="2700" aria-valuemax="6500" aria-valuenow="2700">
<div class="readout"><span class="label">Color</span></div><div class="rail"><div class="fill"></div></div><div class="thumb-hit"><div class="thumb"></div></div>
</section>
</main>
<nav id="solar-controls" aria-label="Sunrise and sunset schedules">
<button class="solar-toggle" type="button" data-schedule="sunrise" aria-label="Toggle sunrise schedule" aria-pressed="false" title="Sunrise schedule"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 18h18M5 14l2-2m10 0 2 2M12 14V4m-4 5 4-5 4 5"/></svg></button>
<button class="solar-toggle" type="button" data-schedule="sunset" aria-label="Toggle sunset schedule" aria-pressed="false" title="Sunset schedule"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 18h18M5 14l2-2m10 0 2 2M12 3v10m-4-4 4 4 4-4"/></svg></button>
</nav>
<div id="failure" role="alert" hidden><span id="failure-mark" aria-hidden="true">!</span><span>Unable to reach the light</span></div>
<script>
const controls=[...document.querySelectorAll('.control')],failure=document.querySelector('#failure'),powerToggle=document.querySelector('#power-toggle'),wattReadout=document.querySelector('#watt-readout'),solarToggles=[...document.querySelectorAll('.solar-toggle')];
const lampOutputMaxWatts=200,lampOutputIdleWatts=0;
let lastMBRRevision=-1,currentPower=false,currentBrightness=0;
function setConnection(connected){failure.hidden=connected}
function clamp(x,min,max){return Math.min(max,Math.max(min,x))}
function renderWatts(){const output=currentPower?lampOutputIdleWatts+(currentBrightness/100)*(lampOutputMaxWatts-lampOutputIdleWatts):lampOutputIdleWatts;wattReadout.textContent='≈'+Math.round(output)+' W'}
function applySchedules(state){if(typeof state.sunriseEnabled==='boolean')solarToggles.find(b=>b.dataset.schedule==='sunrise').setAttribute('aria-pressed',String(state.sunriseEnabled));if(typeof state.sunsetEnabled==='boolean')solarToggles.find(b=>b.dataset.schedule==='sunset').setAttribute('aria-pressed',String(state.sunsetEnabled))}
function setValue(el,value,send=false){const min=+el.dataset.min,max=+el.dataset.max,step=+el.dataset.step;value=clamp(Math.round((value-min)/step)*step+min,min,max);el.value=value;el.setAttribute('aria-valuenow',value);const fraction=(value-min)/(max-min);if(el.dataset.kind==='brightness'){currentBrightness=value;renderWatts()}if(el.dataset.kind==='cct'){const warm=[243,200,71],cool=[159,197,236],t=fraction,rgb=warm.map((v,i)=>Math.round(v+(cool[i]-v)*t));controls[0].style.setProperty('--light-fill',`rgb(${rgb.join(',')})`)}const rect=el.getBoundingClientRect(),hitHeight=Math.min(window.innerHeight*.5,rect.height),center=rect.height*(1-fraction),hitTop=clamp(center-hitHeight/2,0,rect.height-hitHeight),hit=el.querySelector('.thumb-hit'),thumb=hit.querySelector('.thumb'),thumbTop=clamp(center-hitTop-thumb.offsetHeight/2,0,hitHeight-thumb.offsetHeight);hit.style.height=hitHeight+'px';hit.style.top=hitTop+'px';thumb.style.top=thumbTop+'px';el.querySelector('.fill').style.height=(fraction*100)+'%';if(send)scheduleSend(el)}
function applyState(state){const record=state.mbr||{brightness:state.brightness,kelvin:state.kelvin,revision:0},revision=Number(record.revision)||0;if(revision<lastMBRRevision)return;lastMBRRevision=revision;controls.forEach(el=>{if(!el._dirty&&!el._dragging)setValue(el,+record[el.dataset.kind==='brightness'?'brightness':'kelvin'])});if(typeof state.power==='boolean'){currentPower=state.power;document.querySelector('#controls').dataset.power=currentPower?'on':'off';powerToggle.setAttribute('aria-pressed',String(currentPower));renderWatts()}applySchedules(state);setConnection(!!state.connected)}
function syncState(){fetch('/amaran/api/state',{cache:'no-store'}).then(r=>{if(!r.ok)throw Error();return r.json()}).then(applyState).catch(()=>setConnection(false))}
function transmit(el){const requestId=el._requestId=(el._requestId||0)+1;el._dirty=true;fetch('/amaran/api/'+el.dataset.path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({value:+el.value})}).then(r=>{if(!r.ok)throw Error();return r.json()}).then(state=>{if(requestId===el._requestId){setConnection(true);if(state.mbr)applyState({...state,brightness:state.mbr.brightness,kelvin:state.mbr.kelvin})}}).catch(()=>{if(requestId===el._requestId)setConnection(false)}).finally(()=>{if(requestId===el._requestId){el._dirty=false;syncState()}})}
function scheduleSend(el,flush=false){if(flush){clearTimeout(el._timer);el._timer=null;el._lastSend=Date.now();transmit(el);return}const now=Date.now(),wait=Math.max(0,120-(now-(el._lastSend||0)));if(wait===0){el._lastSend=now;transmit(el)}else{clearTimeout(el._timer);el._timer=setTimeout(()=>{el._lastSend=Date.now();el._timer=null;transmit(el)},wait)}}
function updateFromPointer(el,event){const rect=el.getBoundingClientRect(),y=event.clientY-(el._dragOffset||0),fraction=clamp(1-(y-rect.top)/rect.height,0,1),min=+el.dataset.min,max=+el.dataset.max;setValue(el,min+fraction*(max-min),true)}
for(const el of controls){el.addEventListener('pointerdown',event=>{event.preventDefault();el._dragging=true;const rect=el.getBoundingClientRect(),min=+el.dataset.min,max=+el.dataset.max,fraction=(+el.value-min)/(max-min),centerY=rect.top+rect.height*(1-fraction);el._dragOffset=event.target.closest('.thumb-hit')?event.clientY-centerY:0;el.setPointerCapture(event.pointerId);updateFromPointer(el,event)});el.addEventListener('pointermove',event=>{if(el.hasPointerCapture(event.pointerId))updateFromPointer(el,event)});el.addEventListener('pointerup',event=>{if(el.hasPointerCapture(event.pointerId)){updateFromPointer(el,event);scheduleSend(el,true);el._dragging=false;el._dragOffset=0}});el.addEventListener('pointercancel',()=>{el._dragging=false;scheduleSend(el,true)});el.addEventListener('keydown',event=>{const step=+el.dataset.step;let delta=0;if(event.key==='ArrowUp'||event.key==='ArrowRight')delta=step;else if(event.key==='ArrowDown'||event.key==='ArrowLeft')delta=-step;else if(event.key==='PageUp')delta=step*10;else if(event.key==='PageDown')delta=-step*10;else return;event.preventDefault();setValue(el,+el.value+delta,true);scheduleSend(el,true)})}
powerToggle.addEventListener('click',()=>{powerToggle.disabled=true;fetch('/amaran/api/power',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({on:!currentPower})}).then(r=>{if(!r.ok)throw Error();return r.json()}).then(applyState).catch(()=>setConnection(false)).finally(()=>{powerToggle.disabled=false})});
for(const button of solarToggles){button.addEventListener('click',()=>{button.disabled=true;const name=button.dataset.schedule,enabled=button.getAttribute('aria-pressed')!=='true';fetch('/amaran/api/schedule',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({name,enabled})}).then(r=>{if(!r.ok)throw Error();return r.json()}).then(state=>{applySchedules(state);setConnection(true)}).catch(()=>setConnection(false)).finally(()=>{button.disabled=false})})}
window.addEventListener('resize',()=>controls.forEach(el=>setValue(el,+el.value)));
syncState();setInterval(syncState,400);
</script>
</body>
</html>

"""#
}
