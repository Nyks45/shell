// Pacman's C locale terminal bars end in [bar] percentage. Transaction
// bars include (current/total). Pacman download bars report a file or Total.
function parse(line) {
    const bar = line.match(/^(.*?)\s*\[[^\]]*\]\s*(\d{1,3})%$/);
    if (!bar)
        return null;
    const percent = Number(bar[2]);
    if (percent > 100)
        return null;

    const status = bar[1].trim().replace(/\s{2,}/g, " ");
    const counter = status.match(/^\(\s*(\d+)\/\s*(\d+)\) (?:installing|upgrading|downgrading|reinstalling|removing) /);
    if (counter) {
        const current = Number(counter[1]);
        const total = Number(counter[2]);
        if (current > 0 && current <= total)
            return { text: `${status} · ${percent}%`, fraction: (current - 1 + percent / 100) / total };
    }
    return { text: `${status} · ${percent}%`, fraction: percent / 100 };
}
