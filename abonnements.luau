-- Suivi des abonnements : détecte automatiquement les dépenses récurrentes
-- (mensuelles, bimestrielles, trimestrielles, semestrielles, annuelles) à
-- partir de l'historique, repère les hausses de tarif et les abonnements
-- inactifs, et permet de les ajouter en un clic à l'échéancier.

-- Texte dans la langue de l'interface : bp.language vaut "fr" ou "en" (les
-- extensions sont rechargées quand l'utilisateur change de langue).
local function tr(fr, en)
	return if bp.language == "en" then en else fr
end

local ui = bp.ui
local STORE_IGNORED = "ignores" -- liste des faux positifs masqués par l'utilisateur

-- ─────────────────────────── Utilitaires de texte ───────────────────────────

local function trim(text)
	if type(text) ~= "string" then
		return ""
	end
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Retire le préfixe de ventilation « [1/2] » si la ligne est issue d'un split.
local function base_payee_text(op)
	if op.split_info and type(op.split_info.payee) == "string" then
		return trim(op.split_info.payee)
	end
	local s = trim(op.payee)
	if s:sub(1, 1) == "[" then
		local close = s:find("]", 1, true)
		if close and close <= 7 and close < #s then
			local inner = s:sub(2, close - 1)
			if inner:match("^%d+/%d+$") then
				return trim(s:sub(close + 1))
			end
		end
	end
	return s
end

-- Normalise un libellé de tiers pour regrouper les opérations d'un même
-- abonnement malgré les dates, références ou préfixes bancaires variables
-- (ex. « PRLV SEPA NETFLIX.COM 202603 » et « PRLV SEPA NETFLIX.COM 202604 »).
local function normalize_payee(raw)
	local s = trim(raw):lower()
	if s == "" then
		return ""
	end
	-- Retire les préfixes bancaires courants (en début de libellé).
	local prefixes = {
		"^prlv%s+sepa%s+",
		"^prelevement%s+sepa%s+",
		"^prlv%s+",
		"^prelevement%s+",
		"^prélèvement%s+sepa%s+",
		"^prélèvement%s+",
		"^cb%s+",
		"^carte%s+",
		"^vir%s+sepa%s+",
		"^vir%s+",
		"^virement%s+",
		"^sepa%s+",
		"^facture%s+",
		"^paiement%s+",
	}
	for _, pat in prefixes do
		s = s:gsub(pat, "")
	end
	-- Retire les dates intégrées dans le libellé (jj/mm/aaaa, aaaa-mm-jj, jj/mm).
	s = s:gsub("%d%d%d%d%-%d%d%-%d%d", " ")
	s = s:gsub("%d%d/%d%d/%d%d%d%d", " ")
	s = s:gsub("%d%d/%d%d/%d%d", " ")
	s = s:gsub("%d%d/%d%d", " ")
	-- Retire les numéros de référence / mandat longs (4 chiffres ou plus).
	s = s:gsub("%d%d%d%d+", " ")
	-- Remplace la ponctuation résiduelle par des espaces et compacte.
	s = s:gsub("[%*%#%_%-%/\\:;,%+%?%!%(%)%[%]]+", " ")
	s = s:gsub("%s+", " ")
	return trim(s)
end

-- ─────────────────────────── Utilitaires statistiques ───────────────────────────

local function median(values)
	if #values == 0 then
		return 0
	end
	local copy = {}
	for i, v in values do
		copy[i] = v
	end
	table.sort(copy)
	local mid = math.floor(#copy / 2)
	if #copy % 2 == 1 then
		return copy[mid + 1]
	end
	return (copy[mid] + copy[mid + 1]) / 2
end

-- ─────────────────────────── Stockage des ignorés ───────────────────────────
-- Les faux positifs masqués par l'utilisateur (ex. supermarché fréquent) sont
-- rangés dans bp.store (dans le fichier de comptes) sous la forme { [id] = true }.

local function load_ignored()
	local stored = bp.store.get(STORE_IGNORED)
	if type(stored) == "table" then
		return stored
	end
	return {}
end

local function set_ignored(id, value)
	local map = load_ignored()
	if value then
		map[id] = true
	else
		map[id] = nil
	end
	bp.store.set(STORE_IGNORED, map)
end

-- ─────────────────────────── Cadences reconnues ───────────────────────────

local CADENCES = {
	{
		code = "monthly",
		label_fr = "Mensuel",
		label_en = "Monthly",
		every = 1,
		unit = "months",
		months = 1,
		period_days = 30.44,
		min_count = 3,
		med_min = 26,
		med_max = 35,
		gap_min = 24,
		gap_max = 38,
	},
	{
		code = "bimonthly",
		label_fr = "Bimestriel",
		label_en = "Bimonthly",
		every = 2,
		unit = "months",
		months = 2,
		period_days = 60.88,
		min_count = 2,
		med_min = 55,
		med_max = 68,
		gap_min = 50,
		gap_max = 72,
	},
	{
		code = "quarterly",
		label_fr = "Trimestriel",
		label_en = "Quarterly",
		every = 3,
		unit = "months",
		months = 3,
		period_days = 91.31,
		min_count = 2,
		med_min = 84,
		med_max = 99,
		gap_min = 78,
		gap_max = 105,
	},
	{
		code = "semiannual",
		label_fr = "Semestriel",
		label_en = "Semi-annual",
		every = 6,
		unit = "months",
		months = 6,
		period_days = 182.62,
		min_count = 2,
		med_min = 172,
		med_max = 195,
		gap_min = 165,
		gap_max = 200,
	},
	{
		code = "annual",
		label_fr = "Annuel",
		label_en = "Annual",
		every = 1,
		unit = "years",
		months = 12,
		period_days = 365.25,
		min_count = 2,
		med_min = 350,
		med_max = 380,
		gap_min = 340,
		gap_max = 390,
	},
}

-- Avance une date estimée jusqu'à la prochaine échéance >= aujourd'hui.
local function next_future_date(last_date, cadence, today)
	local d = last_date
	for _ = 1, 36 do
		if cadence.unit == "years" then
			d = d:add_years(cadence.every)
		else
			d = d:add_months(cadence.every)
		end
		if d >= today then
			return d
		end
	end
	return d
end

-- ─────────────────────────── Moteur de détection ───────────────────────────

-- Construit un index des échéances actives de l'échéancier pour signaler les
-- abonnements déjà planifiés et éviter les doublons à l'ajout.
local function build_schedule_index()
	local idx = {}
	for _, sch in bp.schedules() do
		if not sch.finished and sch.account then
			local key = normalize_payee(sch.payee)
			if key ~= "" then
				idx[sch.account.uid .. "::" .. key] = true
			end
		end
	end
	return idx
end

-- Analyse les dépenses d'un ou plusieurs comptes et renvoie la liste triée
-- des abonnements détectés (du plus coûteux par mois au moins coûteux).
local function detect_subscriptions(scope, window_months)
	local today = bp.today()
	local from_date = today:add_months(-window_months)
	local accounts
	if scope == "all" then
		accounts = bp.accounts()
	else
		accounts = { bp.current_account() }
	end

	local schedule_index = build_schedule_index()
	local ignored_map = load_ignored()
	local groups = {}

	-- 1. Regroupe les dépenses hors transferts par (compte, tiers normalisé).
	for _, acc in accounts do
		local ops = acc:operations({ from = from_date, to = today, max = -0.01 })
		for _, op in ops do
			if not op.is_transfer and op.amount < 0 then
				local raw_payee = base_payee_text(op)
				local norm = normalize_payee(raw_payee)
				if norm ~= "" and #norm >= 2 then
					local id = acc.uid .. "::" .. norm
					local g = groups[id]
					if not g then
						g = {
							id = id,
							account = acc,
							norm = norm,
							ops = {},
						}
						groups[id] = g
					end
					table.insert(g.ops, {
						date = op.date,
						amount = math.abs(op.amount),
						payee = raw_payee,
						details = op.details,
						mode = op.mode,
						category = op.category,
					})
				end
			end
		end
	end

	-- 2. Pour chaque groupe, vérifie la régularité des intervalles et des montants.
	local results = {}
	for _, g in groups do
		local list = g.ops
		if #list >= 2 then
			table.sort(list, function(a, b)
				return a.date < b.date
			end)

			-- Calcule les écarts en jours entre opérations consécutives.
			local gaps = {}
			for i = 1, #list - 1 do
				table.insert(gaps, list[i + 1].date - list[i].date)
			end
			local med_gap = median(gaps)

			-- Statistiques sur les montants (en valeur absolue).
			local amounts = {}
			local min_amt = list[1].amount
			local max_amt = list[1].amount
			local sum_amt = 0
			for i, item in list do
				amounts[i] = item.amount
				if item.amount < min_amt then
					min_amt = item.amount
				end
				if item.amount > max_amt then
					max_amt = item.amount
				end
				sum_amt += item.amount
			end
			local med_amt = median(amounts)
			local avg_amt = sum_amt / #list

			-- Compte la proportion de paires consécutives au montant identique (±2 %).
			local stable_pairs = 0
			for i = 1, #list - 1 do
				local a = list[i].amount
				local b = list[i + 1].amount
				local ref = math.max(a, b, 0.01)
				if math.abs(a - b) / ref <= 0.02 then
					stable_pairs += 1
				end
			end
			local stable_ratio = stable_pairs / (#list - 1)

			-- Cherche une cadence reconnue qui correspond aux écarts observés.
			local matched_cadence = nil
			for _, cad in CADENCES do
				if med_gap >= cad.med_min and med_gap <= cad.med_max then
					local ok_gaps = 0
					for _, gap in gaps do
						if gap >= cad.gap_min and gap <= cad.gap_max then
							ok_gaps += 1
						end
					end
					local gap_ratio = ok_gaps / #gaps
					-- Pour le mensuel avec seulement 2 occurrences, exige un montant quasi identique.
					local count_ok = #list >= cad.min_count
						or (cad.code == "monthly" and #list == 2 and stable_ratio >= 1.0)
					if count_ok and gap_ratio >= 0.70 then
						matched_cadence = cad
						break
					end
				end
			end

			-- Vérifie que les montants sont suffisamment réguliers pour exclure
			-- les achats variables (courses, carburant, restaurants…).
			local spread = if med_amt > 0 then (max_amt - min_amt) / med_amt else 1
			local amount_ok = (spread <= 0.35) or (stable_ratio >= 0.65)

			if matched_cadence and amount_ok then
				local latest = list[#list]
				local last_amt = latest.amount

				-- Compare le dernier prélèvement à la médiane des précédents pour
				-- détecter une hausse ou une baisse significative (> 2 % et >= 0,50).
				local prev_amounts = {}
				for i = 1, #list - 1 do
					table.insert(prev_amounts, list[i].amount)
				end
				local baseline = median(prev_amounts)
				local delta = bp.round(last_amt - baseline, 2)
				local delta_pct = if baseline > 0 then (delta / baseline) * 100 else 0
				local trend = "stable"
				if delta >= 0.50 and delta_pct > 2.0 then
					trend = "hike"
				elseif delta <= -0.50 and delta_pct < -2.0 then
					trend = "drop"
				end

				-- Un abonnement non prélevé depuis plus de 1,6× sa période + 10 j
				-- est considéré comme inactif (probablement résilié).
				local days_since = today - latest.date
				local inactive = days_since > (matched_cadence.period_days * 1.6 + 10)
				local monthly_cost = bp.round(last_amt / matched_cadence.months, 2)
				local annual_cost = bp.round(monthly_cost * 12, 2)
				local estimated_next = if matched_cadence.unit == "years"
					then latest.date:add_years(matched_cadence.every)
					else latest.date:add_months(matched_cadence.every)

				table.insert(results, {
					id = g.id,
					account = g.account,
					account_name = g.account.name,
					currency = g.account.currency,
					norm = g.norm,
					payee = latest.payee,
					details = latest.details,
					mode = latest.mode,
					category = latest.category,
					cadence = matched_cadence,
					cadence_label = tr(matched_cadence.label_fr, matched_cadence.label_en),
					count = #list,
					last_date = latest.date,
					estimated_next = estimated_next,
					next_schedule_date = next_future_date(latest.date, matched_cadence, today),
					day = latest.date.day,
					last_amount = last_amt,
					avg_amount = bp.round(avg_amt, 2),
					baseline = bp.round(baseline, 2),
					delta = delta,
					delta_pct = bp.round(delta_pct, 1),
					trend = trend, -- "stable" | "hike" | "drop"
					inactive = inactive,
					scheduled = schedule_index[g.id] == true,
					ignored = ignored_map[g.id] == true,
					monthly_cost = monthly_cost,
					annual_cost = annual_cost,
				})
			end
		end
	end

	-- Tri : actifs d'abord, puis par coût mensuel décroissant.
	table.sort(results, function(a, b)
		if a.inactive ~= b.inactive then
			return not a.inactive
		end
		if a.monthly_cost ~= b.monthly_cost then
			return a.monthly_cost > b.monthly_cost
		end
		return a.payee:lower() < b.payee:lower()
	end)

	return results
end

-- ─────────────────────────── Export CSV ───────────────────────────

local function csv_escape(value, sep)
	local s = tostring(value or "")
	if s:find(sep, 1, true) or s:find('"', 1, true) or s:find("\n", 1, true) then
		s = '"' .. s:gsub('"', '""') .. '"'
	end
	return s
end

local function format_csv_number(n)
	local s = string.format("%.2f", n or 0)
	if bp.language ~= "en" then
		s = s:gsub("%.", ",")
	end
	return s
end

local function status_plain_text(sub)
	if sub.ignored then
		return tr("Ignoré", "Ignored")
	end
	if sub.inactive then
		return tr("Inactif", "Inactive")
	end
	if sub.trend == "hike" then
		return tr(
			`Hausse +{math.floor(sub.delta_pct + 0.5)} %`,
			`Increase +{math.floor(sub.delta_pct + 0.5)}%`
		)
	end
	if sub.trend == "drop" then
		return tr(
			`Baisse {math.floor(sub.delta_pct - 0.5)} %`,
			`Decrease {math.floor(sub.delta_pct - 0.5)}%`
		)
	end
	if sub.scheduled then
		return tr("Échéancier", "Scheduled")
	end
	return tr("Actif", "Active")
end

local function build_csv(items)
	local sep = if bp.language == "en" then "," else ";"
	local lines = {
		table.concat({
			tr("Abonnement", "Subscription"),
			tr("Compte", "Account"),
			tr("Catégorie", "Category"),
			tr("Rythme", "Frequency"),
			tr("Dernier montant", "Last amount"),
			tr("Coût mensuel", "Monthly cost"),
			tr("Coût annuel", "Annual cost"),
			tr("Dernier prélèvement", "Last charge"),
			tr("Prochain estimé", "Estimated next"),
			tr("Occurrences", "Occurrences"),
			tr("Statut", "Status"),
		}, sep),
	}
	for _, sub in items do
		table.insert(lines, table.concat({
			csv_escape(sub.payee, sep),
			csv_escape(sub.account_name, sep),
			csv_escape(sub.category or "", sep),
			csv_escape(sub.cadence_label, sep),
			format_csv_number(-sub.last_amount),
			format_csv_number(-sub.monthly_cost),
			format_csv_number(-sub.annual_cost),
			tostring(sub.last_date),
			tostring(sub.estimated_next),
			tostring(sub.count),
			csv_escape(status_plain_text(sub), sep),
		}, sep))
	end
	-- BOM UTF-8 pour une ouverture directe avec accents dans Excel.
	return "\239\187\191" .. table.concat(lines, "\n") .. "\n"
end

-- ─────────────────────────── Textes d'aide (?) ───────────────────────────
-- Chaque bouton (?) ouvre une boîte de dialogue concise et structurée sans
-- jamais perturber l'alignement ni la hauteur de la fenêtre principale.

local function show_help_detection()
	ui.alert(
		tr(
			"Comment les abonnements sont détectés :\n\n"
				.. "• Dépenses analysées : uniquement les sorties d'argent hors transferts entre comptes, sur la période choisie (12, 18 ou 24 mois).\n"
				.. "• Regroupement intelligent : les préfixes bancaires (PRLV SEPA, CB…), dates et numéros de référence sont ignorés pour regrouper un même fournisseur.\n"
				.. "• Cadences reconnues : mensuelle (≥ 3 fois, ou 2 fois au centime près), bimestrielle, trimestrielle, semestrielle et annuelle (≥ 2 fois).\n"
				.. "• Filtre anti-faux positifs : les montants doivent rester cohérents dans le temps, ce qui écarte les courses ou restaurants.\n"
				.. "• Si un commerce régulier apparaît quand même, sélectionnez-le et cliquez sur « Ignorer ».",
			"How subscriptions are detected:\n\n"
				.. "• Analyzed transactions: only outflows excluding inter-account transfers, over the chosen period (12, 18, or 24 months).\n"
				.. "• Smart grouping: bank prefixes (PRLV SEPA, CB…), dates, and reference numbers are stripped to group the same vendor.\n"
				.. "• Supported frequencies: monthly (≥ 3 times, or 2 identical charges), bimonthly, quarterly, semi-annual, and annual (≥ 2 times).\n"
				.. "• Anti-false-positive filter: amounts must stay consistent over time, filtering out groceries or dining.\n"
				.. "• If a regular merchant still shows up, select it and click “Ignore”."
		),
		{ title = tr("Aide — Détection des abonnements", "Help — Subscription detection") }
	)
end

local function show_help_metrics()
	ui.alert(
		tr(
			"Comprendre les indicateurs et les statuts :\n\n"
				.. "• Coût mensuel : somme des abonnements ACTIFS ramenés au mois (un abonnement annuel de 120 € compte pour 10 €/mois).\n"
				.. "• Coût annuel : projection sur 12 mois des abonnements actifs.\n"
				.. "• Hausse / Baisse : le dernier prélèvement diffère de plus de 2 % (et d'au moins 0,50) par rapport à la médiane précédente.\n"
				.. "• Inactif : aucun prélèvement depuis plus de 1,6 fois la période habituelle (+10 jours) — abonnement probablement résilié. Les inactifs ne comptent pas dans le coût mensuel.\n"
				.. "• Échéancier : l'abonnement existe déjà dans l'échéancier de BankPerfect.",
			"Understanding metrics and statuses:\n\n"
				.. "• Monthly cost: sum of ACTIVE subscriptions normalized per month (a €120 annual plan counts as €10/month).\n"
				.. "• Annual cost: 12-month projection of active subscriptions.\n"
				.. "• Increase / Decrease: the latest charge differs by more than 2% (and at least 0.50) from the previous median.\n"
				.. "• Inactive: no charge for over 1.6× the usual period (+10 days) — likely cancelled. Inactive items are excluded from the monthly cost.\n"
				.. "• Scheduled: already tracked in BankPerfect's Scheduler."
		),
		{ title = tr("Aide — Indicateurs et statuts", "Help — Metrics and statuses") }
	)
end

local function show_help_actions()
	ui.alert(
		tr(
			"Actions disponibles sur l'abonnement sélectionné :\n\n"
				.. "• Voir dans la grille (ou double-clic sur une ligne) : affiche le compte concerné et filtre la grille sur ce tiers pour consulter tout son historique.\n"
				.. "• Ajouter à l'échéancier : crée automatiquement l'échéance récurrente (même compte, mode, catégorie, montant et jour du mois) à partir de la prochaine date estimée.\n"
				.. "• Ignorer / Rétablir : masque un faux positif dans ce fichier de comptes. Cochez « Afficher les ignorés » pour le retrouver et le rétablir à tout moment.",
			"Available actions for the selected subscription:\n\n"
				.. "• Show in grid (or double-click a row): switches to the account and filters the grid on this payee to inspect all past charges.\n"
				.. "• Add to scheduler: creates the recurring scheduled transaction (same account, method, category, amount, and day of month) starting on the next estimated date.\n"
				.. "• Ignore / Restore: hides a false positive in this accounts file. Enable “Show ignored” to view and restore it anytime."
		),
		{ title = tr("Aide — Actions sur un abonnement", "Help — Subscription actions") }
	)
end

local function show_help_chart()
	ui.alert(
		tr(
			"Lecture du graphique :\n\n"
				.. "• Seuls les abonnements ACTIFS (et non ignorés) sont représentés, en coût mensuel équivalent.\n"
				.. "• Par abonnement : affiche jusqu'aux 12 abonnements les plus coûteux par mois.\n"
				.. "• Par catégorie : regroupe vos abonnements actifs par catégorie (les lignes sans catégorie apparaissent dans « Sans catégorie »).\n"
				.. "• Survolez une barre pour voir le montant exact.",
			"Reading the chart:\n\n"
				.. "• Only ACTIVE (non-ignored) subscriptions are included, normalized to their monthly equivalent cost.\n"
				.. "• By subscription: shows up to the 12 most expensive monthly subscriptions.\n"
				.. "• By category: groups active subscriptions by category (uncategorized items appear under “Uncategorized”).\n"
				.. "• Hover any bar to see its exact amount."
		),
		{ title = tr("Aide — Répartition graphique", "Help — Chart breakdown") }
	)
end

local function show_help_overview()
	ui.alert(
		tr(
			"Guide rapide — Suivi des abonnements :\n\n"
				.. "1. Choisissez le périmètre (compte affiché ou tous les comptes) et la durée d'historique (18 mois conseillé pour détecter aussi les abonnements annuels).\n"
				.. "2. Vérifiez vos totaux mensuel et annuel, ainsi que les éventuelles hausses de tarif signalées en orange.\n"
				.. "3. Cliquez sur une ligne pour consulter son détail, l'ajouter à l'échéancier ou ignorer un faux positif (double-clic pour filtrer la grille).\n"
				.. "4. Utilisez l'onglet « Répartition graphique » pour visualiser les postes les plus lourds, ou « Exporter CSV… » pour ouvrir la liste dans un tableur.",
			"Quick guide — Subscriptions tracker:\n\n"
				.. "1. Pick the scope (current account or all accounts) and history window (18 months recommended to catch annual subscriptions too).\n"
				.. "2. Review your monthly and annual totals, plus any price increases highlighted in orange.\n"
				.. "3. Click a row to inspect details, add it to the Scheduler, or ignore a false positive (double-click to filter the grid).\n"
				.. "4. Switch to “Chart breakdown” to visualize your largest recurring costs, or click “Export CSV…” to open the list in a spreadsheet."
		),
		{ title = tr("Aide — Suivi des abonnements", "Help — Subscriptions tracker") }
	)
end

-- ─────────────────────────── Déclaration de l'extension ───────────────────────────

bp.extension({
	name = tr("Suivi des abonnements", "Subscriptions tracker"),
	description = tr(
		"Détecte automatiquement vos abonnements et dépenses récurrentes, repère les hausses de tarif et permet de les ajouter à l'échéancier.",
		"Automatically detects recurring expenses and subscriptions, spots price hikes, and lets you add them to the Scheduler."
	),
	version = "1.0",
	author = "BankPerfect",
})

bp.command({
	id = "abonnements", -- identifiant stable, indépendant de la langue
	title = tr("Suivi des abonnements…", "Subscriptions tracker…"),
	icon = "arrows-clockwise",
	shortcut = "Ctrl+Alt+A",
	menu = { "reports", "account" }, -- menu Rapports + clic droit sur un compte
	needs = "file",
	description = tr(
		"Analyse l'historique pour lister les abonnements, leur coût mensuel et les hausses de tarif.",
		"Scans transaction history to list subscriptions, monthly cost, and price increases."
	),
	run = function()
		local state = {
			scope = "current", -- "current" | "all"
			window_months = 18, -- 12 | 18 | 24
			filter = "all", -- "all" | "active" | "hikes" | "inactive"
			show_ignored = false,
			tab = "list", -- "list" | "chart"
			chart_mode = "payee", -- "payee" | "category"
			selected = nil,
			revision = 0, -- incrémenté après ajout à l'échéancier ou masquage
		}

		-- Calcule les abonnements filtrés et les métriques globales pour l'état courant.
		local function analyze(s)
			local all_detected = detect_subscriptions(s.scope, s.window_months)
			local visible = {}
			local active_count = 0
			local inactive_count = 0
			local hike_count = 0
			local scheduled_count = 0
			local ignored_count = 0
			local monthly_total = 0

			for _, sub in all_detected do
				if sub.ignored then
					ignored_count += 1
				else
					if sub.inactive then
						inactive_count += 1
					else
						active_count += 1
						monthly_total += sub.monthly_cost
						if sub.trend == "hike" then
							hike_count += 1
						end
					end
					if sub.scheduled then
						scheduled_count += 1
					end
				end

				local keep = (not sub.ignored or s.show_ignored)
				if keep then
					if s.filter == "active" then
						keep = not sub.inactive and not sub.ignored
					elseif s.filter == "hikes" then
						keep = not sub.inactive and not sub.ignored and sub.trend == "hike"
					elseif s.filter == "inactive" then
						keep = sub.inactive and not sub.ignored
					end
				end
				if keep then
					table.insert(visible, sub)
				end
			end

			return {
				all = all_detected,
				visible = visible,
				active_count = active_count,
				inactive_count = inactive_count,
				hike_count = hike_count,
				scheduled_count = scheduled_count,
				ignored_count = ignored_count,
				monthly_total = bp.round(monthly_total, 2),
				annual_total = bp.round(monthly_total * 12, 2),
			}
		end

		local function find_by_id(list, id)
			if not id then
				return nil
			end
			for _, sub in list do
				if sub.id == id then
					return sub
				end
			end
			return nil
		end

		-- Ouvre le compte de l'abonnement et filtre la grille sur son tiers normalisé
		-- (sans dates ni références variables, afin de retrouver toutes les occurrences).
		local function filter_in_grid(sub, win)
			sub.account:show()
			bp.filter({ payee = sub.norm })
			win:close(nil)
		end

		ui.window({
			title = tr("Suivi des abonnements", "Subscriptions tracker"),
			icon = "arrows-clockwise",
			size = "large",
			subtitle = tr(
				"Dépenses récurrentes détectées automatiquement dans votre historique. Cliquez sur les (?) pour obtenir des explications.",
				"Recurring expenses automatically detected in your history. Click any (?) link for details."
			),
			state = state,
			view = function(s)
				local data = analyze(s)
				local currency = bp.current_account().currency
				local items = {}

				-- 1. Critères d'analyse : exactement 3 champs dans un ui.row afin
				-- que chaque champ reste <= 360 px (libellé toujours au-dessus, alignement constant).
				table.insert(items, ui.section({
					title = tr("Critères d'analyse", "Analysis criteria"),
					icon = "sliders-horizontal",
					ui.row({
						ui.select({
							"scope",
							label = tr("Périmètre", "Scope"),
							options = {
								{ value = "current", label = tr("Compte affiché", "Current account") },
								{ value = "all", label = tr("Tous les comptes", "All accounts") },
							},
						}),
						ui.select({
							"window_months",
							label = tr("Historique analysé", "History window"),
							options = {
								{ value = 12, label = tr("12 derniers mois", "Last 12 months") },
								{ value = 18, label = tr("18 derniers mois", "Last 18 months") },
								{ value = 24, label = tr("24 derniers mois", "Last 24 months") },
							},
						}),
						ui.select({
							"filter",
							label = tr("Filtre de statut", "Status filter"),
							options = {
								{ value = "all", label = tr("Tous les statuts", "All statuses") },
								{ value = "active", label = tr("Actifs uniquement", "Active only") },
								{ value = "hikes", label = tr("Hausses de tarif", "Price increases") },
								{ value = "inactive", label = tr("Inactifs (résiliés ?)", "Inactive (cancelled?)") },
							},
						}),
					}),
					ui.row({
						ui.switch({
							"show_ignored",
							label = tr(
								`Afficher les ignorés ({data.ignored_count})`,
								`Show ignored ({data.ignored_count})`
							),
						}),
					}),
					ui.row({
						align = "right",
						ui.button({
							tr("(?) Comment fonctionne la détection ?", "(?) How does detection work?"),
							icon = "question",
							style = "link",
							on_click = function()
								show_help_detection()
							end,
						}),
					}),
				}))

				-- 2. Trois cartes d'indicateurs clés (3 colonnes = >= 210 px par carte,
				-- aucun retour à la ligne inopiné sur les montants ou libellés).
				local alerts_value
				local alerts_color
				local alerts_icon
				if data.hike_count > 0 then
					alerts_value = tr(
						if data.hike_count == 1 then "1 hausse" else `{data.hike_count} hausses`,
						if data.hike_count == 1 then "1 increase" else `{data.hike_count} increases`
					)
					alerts_color = "warning"
					alerts_icon = "warning"
				else
					alerts_value = tr("Tarifs stables", "Stable prices")
					alerts_color = "positive"
					alerts_icon = "check-circle"
				end

				table.insert(items, ui.columns({
					ui.stat({
						label = tr("Coût mensuel", "Monthly cost"),
						value = ui.money(-data.monthly_total, { currency = currency }),
						icon = "coins",
						color = if data.monthly_total > 0 then "negative" else "muted",
						hint = tr(
							if data.active_count <= 1 then `{data.active_count} abonnement actif` else `{data.active_count} abonnements actifs`,
							if data.active_count <= 1 then `{data.active_count} active subscription` else `{data.active_count} active subscriptions`
						),
					}),
					ui.stat({
						label = tr("Coût annuel", "Annual cost"),
						value = ui.money(-data.annual_total, { currency = currency }),
						icon = "calendar",
						color = if data.annual_total > 0 then "negative" else "muted",
						hint = tr("Projection sur 12 mois", "12-month projection"),
					}),
					ui.stat({
						label = tr("Alertes & suivi", "Alerts & tracking"),
						value = alerts_value,
						icon = alerts_icon,
						color = alerts_color,
						hint = tr(
							`{data.scheduled_count} échéancier · {data.inactive_count} inactif(s)`,
							`{data.scheduled_count} scheduled · {data.inactive_count} inactive`
						),
					}),
				}))

				table.insert(items, ui.row({
					align = "right",
					ui.button({
						tr("(?) Comprendre les indicateurs et statuts", "(?) Understand metrics & statuses"),
						icon = "question",
						style = "link",
						on_click = function()
							show_help_metrics()
						end,
					}),
				}))

				-- 3. Sélecteur de vue (Liste vs Graphique) pour garder une fenêtre aérée.
				table.insert(items, ui.choice({
					"tab",
					options = {
						{ value = "list", label = tr("Liste des abonnements", "Subscriptions list"), icon = "list" },
						{ value = "chart", label = tr("Répartition graphique", "Chart breakdown"), icon = "chart-bar-horizontal" },
					},
				}))

				-- 4A. Onglet Liste : tableau calibré + fiche détaillée de la ligne sélectionnée.
				if s.tab == "list" then
					local rows = {}
					for _, sub in data.visible do
						local status_cell
						if sub.ignored then
							status_cell = ui.cell(tr("Ignoré", "Ignored"), { color = "muted", icon = "eye-slash" })
						elseif sub.inactive then
							status_cell = ui.cell(tr("Inactif", "Inactive"), { color = "muted", icon = "clock" })
						elseif sub.trend == "hike" then
							local pct = math.floor(sub.delta_pct + 0.5)
							status_cell = ui.cell(
								tr(`Hausse +{pct} %`, `Up +{pct}%`),
								{ color = "warning", bold = true, icon = "arrow-up-right" }
							)
						elseif sub.trend == "drop" then
							local pct = math.floor(math.abs(sub.delta_pct) + 0.5)
							status_cell = ui.cell(
								tr(`Baisse -{pct} %`, `Down -{pct}%`),
								{ color = "positive", icon = "arrow-down-right" }
							)
						elseif sub.scheduled then
							status_cell = ui.cell(tr("Échéancier", "Scheduled"), { color = "accent", icon = "calendar-check" })
						else
							status_cell = ui.cell(tr("Actif", "Active"), { color = "positive", icon = "check-circle" })
						end

						local title_cell = if s.scope == "all"
							then `{sub.payee} ({sub.account_name})`
							else sub.payee

						table.insert(rows, {
							title_cell,
							ui.cell(sub.cadence_label, { color = "muted" }),
							ui.money(-sub.last_amount, { currency = sub.currency }),
							ui.money(-sub.monthly_cost, { currency = sub.currency, style = "strong" }),
							ui.cell(tostring(sub.last_date), { align = "center", color = "muted" }),
							status_cell,
							id = sub.id,
						})
					end

					-- Largeurs calibrées : 98 + 105 + 105 + 92 + 145 = 545 px fixes,
					-- la colonne flexible « Abonnement » garde >= 207 px même en 760 px.
					table.insert(items, ui.table({
						columns = {
							tr("Abonnement", "Subscription"),
							{ tr("Rythme", "Frequency"), width = 98 },
							{ tr("Montant", "Amount"), align = "right", width = 105 },
							{ tr("Coût / mois", "Monthly"), align = "right", width = 105 },
							{ tr("Dernier", "Latest"), align = "center", width = 92 },
							{ tr("Statut", "Status"), width = 145 },
						},
						rows = rows,
						select = "selected",
						height = 270,
						empty = tr(
							"Aucun abonnement détecté avec ces critères. Essayez d'élargir la période à 24 mois.",
							"No subscriptions detected with these criteria. Try widening the history window to 24 months."
						),
						on_activate = function(st, id, win)
							local sub = find_by_id(analyze(st).visible, id)
							if sub then
								filter_in_grid(sub, win)
							end
						end,
					}))

					-- Fiche de détail de l'abonnement sélectionné.
					local selected_sub = find_by_id(data.visible, s.selected)
					if selected_sub then
						local variation_hint
						if selected_sub.trend == "hike" then
							local diff_s = bp.money(selected_sub.delta, selected_sub.currency)
							local pct = math.floor(selected_sub.delta_pct + 0.5)
							variation_hint = tr(`+{diff_s} (+{pct} %) vs médiane`, `+{diff_s} (+{pct}%) vs median`)
						elseif selected_sub.trend == "drop" then
							local diff_s = bp.money(selected_sub.delta, selected_sub.currency)
							local pct = math.floor(math.abs(selected_sub.delta_pct) + 0.5)
							variation_hint = tr(`{diff_s} (-{pct} %) vs médiane`, `{diff_s} (-{pct}%) vs median`)
						else
							variation_hint = tr(
								`Montant stable · moy. {bp.money(-selected_sub.avg_amount, selected_sub.currency)}`,
								`Stable · avg. {bp.money(-selected_sub.avg_amount, selected_sub.currency)}`
							)
						end

						local next_label = if selected_sub.inactive
							then tr("Non attendu", "Not expected")
							else tostring(selected_sub.estimated_next)
						local next_hint = if selected_sub.inactive
							then tr(`Dernier le {selected_sub.last_date}`, `Last on {selected_sub.last_date}`)
							else `{selected_sub.cadence_label} · {tr("jour", "day")} {selected_sub.day}`

						local tracking_value = if selected_sub.scheduled
							then tr("Planifié", "Scheduled")
							else tr("Non planifié", "Not scheduled")
						local cat_short = selected_sub.category or tr("Sans catégorie", "Uncategorized")
						if utf8.len(cat_short) and utf8.len(cat_short) > 22 then
							local cut = utf8.offset(cat_short, 22)
							if cut then
								cat_short = cat_short:sub(1, cut - 1) .. "…"
							end
						end
						local tracking_hint = tr(
							`{selected_sub.count} fois · {cat_short}`,
							`{selected_sub.count}× · {cat_short}`
						)

						local can_schedule = not selected_sub.scheduled and not selected_sub.inactive and not selected_sub.ignored

						table.insert(items, ui.section({
							title = `{selected_sub.payee} · {selected_sub.account_name}`,
							icon = "info",
							ui.columns({
								ui.stat({
									label = tr("Dernier montant", "Latest charge"),
									value = ui.money(-selected_sub.last_amount, { currency = selected_sub.currency }),
									icon = "coins",
									color = if selected_sub.trend == "hike" then "warning" else "negative",
									hint = variation_hint,
								}),
								ui.stat({
									label = tr("Prochain estimé", "Estimated next"),
									value = next_label,
									icon = "calendar",
									color = if selected_sub.inactive then "muted" else "accent",
									hint = next_hint,
								}),
								ui.stat({
									label = tr("Échéancier", "Scheduler"),
									value = tracking_value,
									icon = if selected_sub.scheduled then "calendar-check" else "calendar-plus",
									color = if selected_sub.scheduled then "positive" else "muted",
									hint = tracking_hint,
								}),
							}),
							ui.row({
								ui.button({
									tr("Voir dans la grille", "Show in grid"),
									icon = "funnel",
									on_click = function(st, win)
										local sub = find_by_id(analyze(st).visible, st.selected)
										if sub then
											filter_in_grid(sub, win)
										end
									end,
								}),
								ui.button({
									if selected_sub.scheduled
										then tr("Déjà dans l'échéancier", "Already scheduled")
										else tr("Ajouter à l'échéancier", "Add to Scheduler"),
									icon = if selected_sub.scheduled then "calendar-check" else "calendar-plus",
									enabled = can_schedule,
									on_click = function(st)
										local sub = find_by_id(analyze(st).visible, st.selected)
										if not sub or sub.scheduled then
											return
										end
										local confirm_msg = tr(
											`Ajouter « {sub.payee} » ({bp.money(-sub.last_amount, sub.currency)}, {sub.cadence_label:lower()}) à l'échéancier à partir du {sub.next_schedule_date} ?`,
											`Add “{sub.payee}” ({bp.money(-sub.last_amount, sub.currency)}, {sub.cadence_label:lower()}) to the Scheduler starting {sub.next_schedule_date}?`
										)
										if ui.confirm(confirm_msg, { title = tr("Ajouter à l'échéancier", "Add to Scheduler"), ok = tr("Ajouter", "Add") }) then
											bp.add_schedule({
												account = sub.account,
												payee = sub.payee,
												details = sub.details,
												mode = sub.mode,
												category = sub.category,
												amount = -sub.last_amount,
												next_date = sub.next_schedule_date,
												every = sub.cadence.every,
												unit = sub.cadence.unit,
												day = sub.day,
												auto = true,
											})
											st.revision += 1
											ui.toast(tr(
												`« {sub.payee} » ajouté à l'échéancier`,
												`“{sub.payee}” added to Scheduler`
											))
										end
									end,
								}),
								ui.button({
									if selected_sub.ignored then tr("Rétablir", "Restore") else tr("Ignorer", "Ignore"),
									icon = if selected_sub.ignored then "eye" else "eye-slash",
									on_click = function(st)
										local sub = find_by_id(analyze(st).visible, st.selected)
										if not sub then
											return
										end
										local new_ignored = not sub.ignored
										set_ignored(sub.id, new_ignored)
										if new_ignored and not st.show_ignored then
											st.selected = nil
										end
										st.revision += 1
										ui.toast(if new_ignored
											then tr(`« {sub.payee} » ignoré`, `“{sub.payee}” ignored`)
											else tr(`« {sub.payee} » rétabli`, `“{sub.payee}” restored`))
									end,
								}),
							}),
							ui.row({
								align = "right",
								ui.button({
									tr("(?) À quoi servent ces boutons ?", "(?) What do these buttons do?"),
									icon = "question",
									style = "link",
									on_click = function()
										show_help_actions()
									end,
								}),
							}),
						}))
					else
						table.insert(items, ui.notice(
							tr(
								"Cliquez sur une ligne pour afficher son détail, l'ajouter à l'échéancier ou l'ignorer. Double-cliquez pour filtrer la grille.",
								"Click a row to view its details, add it to the Scheduler, or ignore it. Double-click to filter the grid."
							),
							{ color = "accent", icon = "info" }
						))
					end
				else
					-- 4B. Onglet Graphique : coût mensuel par abonnement ou par catégorie.
					local points = {}
					if s.chart_mode == "payee" then
						for _, sub in data.all do
							if not sub.inactive and not sub.ignored then
								table.insert(points, { sub.payee, sub.monthly_cost })
								if #points >= 12 then
									break
								end
							end
						end
					else
						local by_cat = {}
						for _, sub in data.all do
							if not sub.inactive and not sub.ignored then
								local label = sub.category or tr("Sans catégorie", "Uncategorized")
								by_cat[label] = (by_cat[label] or 0) + sub.monthly_cost
							end
						end
						for label, total in by_cat do
							table.insert(points, { label, bp.round(total, 2) })
						end
						table.sort(points, function(a, b)
							return a[2] > b[2]
						end)
					end

					table.insert(items, ui.section({
						title = tr("Coût mensuel des abonnements actifs", "Monthly cost of active subscriptions"),
						icon = "chart-bar-horizontal",
						ui.choice({
							"chart_mode",
							options = {
								{ value = "payee", label = tr("Par abonnement (top 12)", "By subscription (top 12)") },
								{ value = "category", label = tr("Par catégorie", "By category") },
							},
						}),
						ui.chart({
							style = "bars",
							data = points,
							name = tr("Coût mensuel", "Monthly cost"),
							unit = "amount",
							currency = currency,
							height = 300,
						}),
						ui.row({
							align = "right",
							ui.button({
								tr("(?) À propos du graphique", "(?) About this chart"),
								icon = "question",
								style = "link",
								on_click = function()
									show_help_chart()
								end,
							}),
						}),
					}))
				end

				return items
			end,
			buttons = function(s)
				local data = analyze(s)
				return {
					ui.button({
						tr("Aide (?)", "Help (?)"),
						icon = "question",
						on_click = function()
							show_help_overview()
						end,
					}),
					ui.button({
						tr("Exporter CSV…", "Export CSV…"),
						icon = "download-simple",
						enabled = #data.visible > 0,
						on_click = function(st)
							local current = analyze(st)
							if #current.visible == 0 then
								return
							end
							local path = bp.files.save({
								title = tr("Exporter les abonnements", "Export subscriptions"),
								name = tr("abonnements.csv", "subscriptions.csv"),
								text = build_csv(current.visible),
								filters = { CSV = { "csv" } },
							})
							if path then
								ui.toast(tr("Export CSV enregistré", "CSV export saved"))
							end
						end,
					}),
					ui.button({ tr("Fermer", "Close"), primary = true, cancel = true }),
				}
			end,
		})
	end,
})
