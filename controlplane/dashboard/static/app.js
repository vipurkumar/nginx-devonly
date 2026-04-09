/**
 * NPO Dashboard - Live Monitoring SPA
 * Polls the control plane API every 2 seconds and renders upstream/health/metrics data.
 */

(function () {
    'use strict';

    // ---------------------------------------------------------------------------
    // Configuration
    // ---------------------------------------------------------------------------
    var POLL_INTERVAL = 2000; // ms
    var SPARKLINE_POINTS = 30; // how many data points to keep

    // ---------------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------------
    var state = {
        connected: false,
        version: null,
        upstreams: {},    // { name: [ {addr, host, port, weight, down, id}, ... ] }
        healthchecks: {}, // { name: { addr: { status, fail_count, success_count, last_check_time, last_error } } }
        metrics: {},      // { name: { addr: { requests, status_2xx, ... } } }
        // Derived time-series for sparklines
        history: {
            requestRate: [],
            avgResponseTime: [],
            errorRate: []
        },
        prevTotalRequests: null,
        prevPollTime: null
    };

    // ---------------------------------------------------------------------------
    // DOM Refs
    // ---------------------------------------------------------------------------
    var dom = {
        connectionStatus: document.getElementById('connectionStatus'),
        versionLabel: document.getElementById('versionLabel'),
        totalUpstreams: document.getElementById('totalUpstreams'),
        totalServers: document.getElementById('totalServers'),
        healthyCount: document.getElementById('healthyCount'),
        unhealthyCount: document.getElementById('unhealthyCount'),
        requestRate: document.getElementById('requestRate'),
        avgResponseTime: document.getElementById('avgResponseTime'),
        totalRequests: document.getElementById('totalRequests'),
        errorRate: document.getElementById('errorRate'),
        metricsTimestamp: document.getElementById('metricsTimestamp'),
        upstreamBadge: document.getElementById('upstreamBadge'),
        upstreamGroups: document.getElementById('upstreamGroups'),
        requestRateChart: document.getElementById('requestRateChart'),
        responseTimeChart: document.getElementById('responseTimeChart'),
        errorRateChart: document.getElementById('errorRateChart')
    };

    // Track which upstream cards are collapsed
    var collapsedUpstreams = {};

    // ---------------------------------------------------------------------------
    // API Fetching
    // ---------------------------------------------------------------------------
    function fetchJSON(url) {
        return fetch(url).then(function (res) {
            if (!res.ok) throw new Error('HTTP ' + res.status);
            return res.json();
        });
    }

    function pollAll() {
        Promise.all([
            fetchJSON('/api/v1/status'),
            fetchJSON('/api/v1/upstreams'),
            fetchJSON('/api/v1/healthchecks'),
            fetchJSON('/api/v1/metrics')
        ]).then(function (results) {
            var statusData = results[0];
            var upstreamsData = results[1];
            var healthData = results[2];
            var metricsData = results[3];

            state.connected = true;
            state.version = statusData.version || '0.1.0';

            // Upstreams can come as { name: [servers] } or may vary
            state.upstreams = normalizeUpstreams(upstreamsData);
            state.healthchecks = healthData || {};
            state.metrics = normalizeMetrics(metricsData);

            computeDerivedMetrics();
            render();
        }).catch(function () {
            state.connected = false;
            renderConnectionStatus();
        });
    }

    /**
     * The upstreams endpoint returns { name: [ {addr, ...}, ... ] }.
     * If the API wraps it differently we normalize here.
     */
    function normalizeUpstreams(data) {
        if (!data || typeof data !== 'object') return {};
        // If it's wrapped with an "upstream" key (single upstream query), adapt
        if (data.upstream && data.servers) {
            var out = {};
            out[data.upstream] = data.servers;
            return out;
        }
        return data;
    }

    /**
     * Metrics endpoint may return { name: { addr: { ... } } }
     * or { upstream: name, servers: { addr: { ... } } } for a single upstream.
     */
    function normalizeMetrics(data) {
        if (!data || typeof data !== 'object') return {};
        if (data.upstream && data.servers) {
            var out = {};
            out[data.upstream] = data.servers;
            return out;
        }
        return data;
    }

    // ---------------------------------------------------------------------------
    // Derived Metrics (rates, averages, sparkline history)
    // ---------------------------------------------------------------------------
    function computeDerivedMetrics() {
        var now = Date.now();
        var totalReq = 0;
        var totalRt = 0;
        var serverCount = 0;
        var total4xx = 0;
        var total5xx = 0;
        var totalAll = 0;

        var upstreamNames = Object.keys(state.metrics);
        for (var i = 0; i < upstreamNames.length; i++) {
            var servers = state.metrics[upstreamNames[i]];
            if (!servers || typeof servers !== 'object') continue;
            var addrs = Object.keys(servers);
            for (var j = 0; j < addrs.length; j++) {
                var m = servers[addrs[j]];
                if (!m) continue;
                totalReq += m.requests || 0;
                totalRt += m.response_time_avg || 0;
                serverCount++;
                total4xx += m.status_4xx || 0;
                total5xx += m.status_5xx || 0;
                totalAll += m.requests || 0;
            }
        }

        // Request rate
        var rate = 0;
        if (state.prevTotalRequests !== null && state.prevPollTime !== null) {
            var dt = (now - state.prevPollTime) / 1000;
            if (dt > 0) {
                rate = (totalReq - state.prevTotalRequests) / dt;
                if (rate < 0) rate = 0;
            }
        }
        state.prevTotalRequests = totalReq;
        state.prevPollTime = now;

        // Average response time across all servers
        var avgRt = serverCount > 0 ? totalRt / serverCount : 0;

        // Error rate
        var errRate = totalAll > 0 ? ((total4xx + total5xx) / totalAll) * 100 : 0;

        // Push to history
        pushHistory(state.history.requestRate, rate);
        pushHistory(state.history.avgResponseTime, avgRt);
        pushHistory(state.history.errorRate, errRate);
    }

    function pushHistory(arr, value) {
        arr.push(value);
        if (arr.length > SPARKLINE_POINTS) {
            arr.shift();
        }
    }

    // ---------------------------------------------------------------------------
    // Rendering
    // ---------------------------------------------------------------------------
    function render() {
        renderConnectionStatus();
        renderOverview();
        renderMetrics();
        renderUpstreams();
    }

    function renderConnectionStatus() {
        var el = dom.connectionStatus;
        var textEl = el.querySelector('.status-text');
        el.classList.remove('connected', 'disconnected');
        if (state.connected) {
            el.classList.add('connected');
            textEl.textContent = 'Connected';
        } else {
            el.classList.add('disconnected');
            textEl.textContent = 'Disconnected';
        }
        dom.versionLabel.textContent = state.version ? 'v' + state.version : 'v--';
    }

    function renderOverview() {
        var upstreamNames = Object.keys(state.upstreams);
        var totalServers = 0;
        var healthy = 0;
        var unhealthy = 0;

        for (var i = 0; i < upstreamNames.length; i++) {
            var name = upstreamNames[i];
            var servers = state.upstreams[name] || [];
            totalServers += servers.length;

            var hcMap = state.healthchecks[name] || {};
            for (var j = 0; j < servers.length; j++) {
                var s = servers[j];
                var addr = s.addr || (s.host + ':' + s.port);
                var hc = hcMap[addr];
                if (s.down) {
                    unhealthy++;
                } else if (hc && hc.status === 'unhealthy') {
                    unhealthy++;
                } else if (hc && hc.status === 'healthy') {
                    healthy++;
                } else {
                    // unknown counts as healthy for display purposes
                    healthy++;
                }
            }
        }

        dom.totalUpstreams.textContent = upstreamNames.length;
        dom.totalServers.textContent = totalServers;
        dom.healthyCount.textContent = healthy;
        dom.unhealthyCount.textContent = unhealthy;
    }

    function renderMetrics() {
        var hist = state.history;
        var rate = hist.requestRate.length > 0 ? hist.requestRate[hist.requestRate.length - 1] : 0;
        var avgRt = hist.avgResponseTime.length > 0 ? hist.avgResponseTime[hist.avgResponseTime.length - 1] : 0;
        var errR = hist.errorRate.length > 0 ? hist.errorRate[hist.errorRate.length - 1] : 0;

        dom.requestRate.innerHTML = rate.toFixed(1) + ' <small>req/s</small>';
        dom.avgResponseTime.innerHTML = formatMs(avgRt) + ' <small>ms</small>';
        dom.errorRate.innerHTML = errR.toFixed(2) + ' <small>%</small>';

        // Total requests
        var totalReq = 0;
        var names = Object.keys(state.metrics);
        for (var i = 0; i < names.length; i++) {
            var addrs = Object.keys(state.metrics[names[i]] || {});
            for (var j = 0; j < addrs.length; j++) {
                totalReq += (state.metrics[names[i]][addrs[j]] || {}).requests || 0;
            }
        }
        dom.totalRequests.textContent = formatNumber(totalReq);

        dom.metricsTimestamp.textContent = new Date().toLocaleTimeString();

        // Sparklines
        renderSparkline(dom.requestRateChart, hist.requestRate, 'sparkline-blue');
        renderSparkline(dom.responseTimeChart, hist.avgResponseTime, 'sparkline-green');
        renderSparkline(dom.errorRateChart, hist.errorRate, 'sparkline-red');
    }

    function renderUpstreams() {
        var upstreamNames = Object.keys(state.upstreams).sort();
        dom.upstreamBadge.textContent = upstreamNames.length + ' group' + (upstreamNames.length !== 1 ? 's' : '');

        if (upstreamNames.length === 0) {
            dom.upstreamGroups.innerHTML =
                '<div class="empty-state"><p>No upstream groups configured.</p></div>';
            return;
        }

        var html = '';
        for (var i = 0; i < upstreamNames.length; i++) {
            html += renderUpstreamCard(upstreamNames[i]);
        }
        dom.upstreamGroups.innerHTML = html;

        // Attach toggle listeners
        var headers = dom.upstreamGroups.querySelectorAll('.upstream-header');
        for (var k = 0; k < headers.length; k++) {
            headers[k].addEventListener('click', toggleUpstreamCard);
        }
    }

    function renderUpstreamCard(name) {
        var servers = state.upstreams[name] || [];
        var hcMap = state.healthchecks[name] || {};
        var metricsMap = state.metrics[name] || {};
        var collapsed = collapsedUpstreams[name] ? ' collapsed' : '';

        // Count health
        var hCount = 0;
        var uhCount = 0;
        var ukCount = 0;
        for (var i = 0; i < servers.length; i++) {
            var addr = servers[i].addr || (servers[i].host + ':' + servers[i].port);
            var hc = hcMap[addr];
            if (servers[i].down) {
                uhCount++;
            } else if (hc && hc.status === 'unhealthy') {
                uhCount++;
            } else if (hc && hc.status === 'healthy') {
                hCount++;
            } else {
                ukCount++;
            }
        }

        var pillClass = 'all-unknown';
        var pillText = ukCount + ' unknown';
        if (uhCount > 0) {
            pillClass = 'has-unhealthy';
            pillText = uhCount + ' unhealthy';
        } else if (hCount > 0 && ukCount === 0) {
            pillClass = 'all-healthy';
            pillText = 'All healthy';
        } else if (hCount > 0) {
            pillClass = 'all-healthy';
            pillText = hCount + ' healthy';
        }

        var html = '<div class="upstream-card' + collapsed + '" data-upstream="' + esc(name) + '">';
        html += '<div class="upstream-header">';
        html += '<div class="upstream-name"><span class="arrow">&#9660;</span>' + esc(name) + '</div>';
        html += '<div class="upstream-stats">';
        html += '<span class="upstream-stat"><span class="count">' + servers.length + '</span> servers</span>';
        html += '<span class="health-pill ' + pillClass + '">' + pillText + '</span>';
        html += '</div></div>';

        html += '<div class="upstream-body">';
        html += '<table class="server-table"><thead><tr>';
        html += '<th>Server</th><th>Weight</th><th>Status</th>';
        html += '<th>Avg RT</th><th>Requests</th><th>Status Codes</th>';
        html += '<th>Health Check</th>';
        html += '</tr></thead><tbody>';

        for (var j = 0; j < servers.length; j++) {
            html += renderServerRow(servers[j], hcMap, metricsMap);
        }

        if (servers.length === 0) {
            html += '<tr><td colspan="7" style="text-align:center;color:var(--text-tertiary);padding:20px;">No servers</td></tr>';
        }

        html += '</tbody></table></div></div>';
        return html;
    }

    function renderServerRow(server, hcMap, metricsMap) {
        var addr = server.addr || (server.host + ':' + server.port);
        var hc = hcMap[addr] || {};
        var m = metricsMap[addr] || {};

        // Status
        var status = 'unknown';
        if (server.down) {
            status = 'down';
        } else if (hc.status) {
            status = hc.status;
        }

        // Response time class
        var rtAvg = m.response_time_avg || 0;
        var rtClass = 'fast';
        if (rtAvg > 500) rtClass = 'slow';
        else if (rtAvg > 100) rtClass = 'moderate';

        // Status codes
        var s2xx = m.status_2xx || 0;
        var s3xx = m.status_3xx || 0;
        var s4xx = m.status_4xx || 0;
        var s5xx = m.status_5xx || 0;
        var sTotal = s2xx + s3xx + s4xx + s5xx;

        // Health check result
        var hcResult = hc.status || 'unknown';
        var hcTime = hc.last_check_time ? formatTimestamp(hc.last_check_time) : '--';
        var hcError = hc.last_error || '';

        var html = '<tr>';
        html += '<td><span class="server-addr">' + esc(addr) + '</span></td>';
        html += '<td><span class="server-weight">' + (server.weight || 1) + '</span></td>';
        html += '<td><span class="status-badge ' + status + '"><span class="status-badge-dot"></span>' + status + '</span></td>';
        html += '<td><span class="rt-value ' + rtClass + '">' + formatMs(rtAvg) + '</span></td>';
        html += '<td><span class="req-count">' + formatNumber(m.requests || 0) + '</span></td>';
        html += '<td>' + renderStatusCodes(s2xx, s3xx, s4xx, s5xx, sTotal) + '</td>';
        html += '<td>' + renderHealthCheck(hcResult, hcTime, hcError, hc) + '</td>';
        html += '</tr>';
        return html;
    }

    function renderStatusCodes(s2xx, s3xx, s4xx, s5xx, total) {
        if (total === 0) {
            return '<span style="color:var(--text-tertiary);">--</span>';
        }

        var html = '<div class="status-codes">';
        if (s2xx > 0) html += '<span class="status-code-chip c2xx">2xx:' + formatNumber(s2xx) + '</span>';
        if (s3xx > 0) html += '<span class="status-code-chip c3xx">3xx:' + formatNumber(s3xx) + '</span>';
        if (s4xx > 0) html += '<span class="status-code-chip c4xx">4xx:' + formatNumber(s4xx) + '</span>';
        if (s5xx > 0) html += '<span class="status-code-chip c5xx">5xx:' + formatNumber(s5xx) + '</span>';
        html += '</div>';

        // Mini bar
        html += '<div class="status-bar">';
        if (s2xx > 0) html += '<div class="status-bar-segment s2xx" style="width:' + ((s2xx / total) * 100) + '%"></div>';
        if (s3xx > 0) html += '<div class="status-bar-segment s3xx" style="width:' + ((s3xx / total) * 100) + '%"></div>';
        if (s4xx > 0) html += '<div class="status-bar-segment s4xx" style="width:' + ((s4xx / total) * 100) + '%"></div>';
        if (s5xx > 0) html += '<div class="status-bar-segment s5xx" style="width:' + ((s5xx / total) * 100) + '%"></div>';
        html += '</div>';

        return html;
    }

    function renderHealthCheck(result, time, error, hc) {
        var html = '<div class="hc-info">';
        var color = 'var(--unknown)';
        if (result === 'healthy') color = 'var(--healthy)';
        else if (result === 'unhealthy') color = 'var(--unhealthy)';

        html += '<span class="hc-result" style="color:' + color + '">' + esc(result) + '</span>';
        html += '<span class="hc-time">' + esc(time) + '</span>';

        if (hc && (hc.fail_count > 0 || hc.success_count > 0)) {
            html += '<span class="hc-time" style="margin-top:2px;">';
            html += '<span style="color:var(--accent-green);">' + (hc.success_count || 0) + '</span>';
            html += ' / ';
            html += '<span style="color:var(--accent-red);">' + (hc.fail_count || 0) + '</span>';
            html += ' (ok/fail)';
            html += '</span>';
        }

        if (error) {
            html += '<span class="hc-time" style="color:var(--accent-red);" title="' + esc(error) + '">' + truncate(error, 30) + '</span>';
        }

        html += '</div>';
        return html;
    }

    // ---------------------------------------------------------------------------
    // Sparkline SVG Rendering
    // ---------------------------------------------------------------------------
    function renderSparkline(container, data, colorClass) {
        if (!container) return;
        if (data.length < 2) {
            container.innerHTML = '';
            return;
        }

        var w = container.clientWidth || 200;
        var h = container.clientHeight || 40;
        var max = Math.max.apply(null, data);
        if (max === 0) max = 1;
        var step = w / (SPARKLINE_POINTS - 1);

        var points = [];
        for (var i = 0; i < data.length; i++) {
            var x = i * step;
            var y = h - (data[i] / max) * (h - 4) - 2;
            points.push(x.toFixed(1) + ',' + y.toFixed(1));
        }

        var linePath = 'M' + points.join(' L');
        // Area: close path at bottom
        var areaPath = linePath + ' L' + ((data.length - 1) * step).toFixed(1) + ',' + h + ' L0,' + h + ' Z';

        var svg = '<svg viewBox="0 0 ' + w + ' ' + h + '" class="' + colorClass + '" preserveAspectRatio="none">';
        svg += '<path class="sparkline-area" d="' + areaPath + '"/>';
        svg += '<path class="sparkline-line" d="' + linePath + '"/>';
        svg += '</svg>';

        container.innerHTML = svg;
    }

    // ---------------------------------------------------------------------------
    // Toggle upstream card collapse
    // ---------------------------------------------------------------------------
    function toggleUpstreamCard(e) {
        var header = e.currentTarget;
        var card = header.closest('.upstream-card');
        if (!card) return;
        var name = card.getAttribute('data-upstream');
        if (collapsedUpstreams[name]) {
            delete collapsedUpstreams[name];
            card.classList.remove('collapsed');
        } else {
            collapsedUpstreams[name] = true;
            card.classList.add('collapsed');
        }
    }

    // ---------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------
    function esc(str) {
        if (!str) return '';
        var div = document.createElement('div');
        div.appendChild(document.createTextNode(String(str)));
        return div.innerHTML;
    }

    function formatMs(val) {
        if (val === 0) return '0';
        if (val < 1) return val.toFixed(2);
        if (val < 10) return val.toFixed(1);
        return Math.round(val).toString();
    }

    function formatNumber(n) {
        if (n === 0) return '0';
        if (n >= 1000000) return (n / 1000000).toFixed(1) + 'M';
        if (n >= 1000) return (n / 1000).toFixed(1) + 'K';
        return n.toString();
    }

    function formatTimestamp(ts) {
        if (!ts || ts === 0) return '--';
        // Lua uses ngx.now() which returns seconds with fractional part
        var d = new Date(ts * 1000);
        if (isNaN(d.getTime())) return '--';
        return d.toLocaleTimeString();
    }

    function truncate(str, max) {
        if (!str) return '';
        if (str.length <= max) return str;
        return str.substring(0, max) + '...';
    }

    // ---------------------------------------------------------------------------
    // Init
    // ---------------------------------------------------------------------------
    function init() {
        // Initial poll
        pollAll();
        // Repeat
        setInterval(pollAll, POLL_INTERVAL);
    }

    if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', init);
    } else {
        init();
    }
})();
