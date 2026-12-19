pragma Singleton

import QtQuick
import Quickshell
import Caelestia.Config
import qs.services as Shell
import M3Shapes

// Pure projection over Shell.Weather (no duplicate Open-Meteo XHRs or 30 min Timer).
Singleton {
    id: root

    readonly property string city: Shell.Weather.city.trim() || String(GlobalConfig.services.weatherLocation ?? "").trim()
    readonly property bool enabled: city !== "" || (Shell.Weather.loc ?? "") !== ""

    readonly property string place: Shell.Weather.city
    readonly property bool loading: Shell.Weather.ipApiRequestPending
    readonly property string error: ""

    readonly property var current: {
        const c = Shell.Weather.cc;
        if (!c)
            return null;
        return {
            temp: Math.round(c.tempC),
            feels: Math.round(c.feelsLikeC),
            humidity: c.humidity,
            wind: Math.round(c.windSpeed),
            code: Number(c.weatherCode),
            day: c.isDay === 1
        };
    }

    readonly property var days: {
        const list = Shell.Weather.forecast;
        if (!list || list.length === 0)
            return [];
        const cc = Shell.Weather.cc;
        const out = [];
        for (let i = 0; i < list.length; i++) {
            const d = list[i];
            out.push({
                date: new Date(String(d.date).replace(/\//g, "-") + "T12:00"),
                code: Number(d.weatherCode),
                max: Math.round(d.maxTempC),
                min: Math.round(d.minTempC),
                rain: 0,
                sunrise: i === 0 && cc ? time(cc.sunrise) : "",
                sunset: i === 0 && cc ? time(cc.sunset) : ""
            });
        }
        return out;
    }

    readonly property var today: days[0] ?? null

    function describe(code, day = true) {
        if (code === 0) return { text: "Clear", icon: day ? "sunny" : "clear_night", shape: day ? MaterialShape.Sunny : MaterialShape.Circle };
        if (code <= 2) return { text: "Partly cloudy", icon: day ? "partly_cloudy_day" : "partly_cloudy_night", shape: MaterialShape.Cookie9Sided };
        if (code === 3) return { text: "Cloudy", icon: "cloud", shape: MaterialShape.Puffy };
        if (code <= 48) return { text: "Fog", icon: "foggy", shape: MaterialShape.Ghostish };
        if (code <= 57) return { text: "Drizzle", icon: "rainy_light", shape: MaterialShape.Pill };
        if (code <= 67) return { text: "Rain", icon: "rainy", shape: MaterialShape.Slanted };
        if (code <= 77) return { text: "Snow", icon: "weather_snowy", shape: MaterialShape.Flower };
        if (code <= 82) return { text: "Showers", icon: "rainy", shape: MaterialShape.Slanted };
        if (code <= 86) return { text: "Snow showers", icon: "weather_snowy", shape: MaterialShape.Flower };
        return { text: "Thunderstorm", icon: "thunderstorm", shape: MaterialShape.SoftBoom };
    }

    function time(iso) {
        if (!iso)
            return "";
        const s = String(iso);
        const parts = s.includes("T") ? s.split("T") : s.split(" ");
        return parts[1] ?? "";
    }

    function refresh() {
        Shell.Weather.reload();
    }

    function refreshIfOld() {
        if (!Shell.Weather.cc)
            Shell.Weather.reload();
    }
}
