local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local MAX_FOOTNOTE_BYTES = 600

local FootnotePopup = WidgetContainer:extend{
    name = "footnotepopup",
}

local function utf8SnapEnd(s, idx)
    local len = #s
    if idx >= len then return len end
    if idx < 1 then return 0 end
    local nxt = s:byte(idx + 1)
    if nxt and nxt >= 0x80 and nxt < 0xC0 then
        while idx >= 1 do
            local b = s:byte(idx)
            idx = idx - 1
            if b < 0x80 or b >= 0xC0 then break end
        end
    end
    return idx
end

local function truncateUtf8Words(str, max_bytes)
    if not str or str == "" then return "" end
    local clean = str:gsub("[%c]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #clean <= max_bytes then return clean end
    local cut = utf8SnapEnd(clean, max_bytes - 3)
    local slice = clean:sub(1, cut)
    local last_space = slice:match("^.*()%s+")
    if last_space and last_space > math.floor(cut * 0.5) then
        slice = slice:sub(1, last_space - 1)
    end
    return slice:gsub("%s+$", "") .. "..."
end

local function extractTargetRef(link)
    if type(link) == "string" then return link, "" end
    if type(link) == "table" then
        local ref = link.uri or link.xpointer or link.target or link.href or ""
        local txt = link.text or link.label or ""
        return tostring(ref), tostring(txt)
    end
    return "", ""
end

local function isFootnoteLink(link)
    local ref, txt = extractTargetRef(link)
    if ref:match("^https?://") or ref:match("^mailto:") then
        return false
    end
    local lower_ref = ref:lower()
    if lower_ref:match("#fn")
        or lower_ref:match("#note")
        or lower_ref:match("#endnote")
        or lower_ref:match("#ftn")
        or lower_ref:match("#_ftn")
        or lower_ref:match("#f%d+")
        or lower_ref:match("#n%d+")
        or lower_ref:match("footnote")
        or lower_ref:match("endnote") then
        return true
    end
    local t = txt:gsub("^%s+", ""):gsub("%s+$", "")
    if t ~= "" and (t:match("^%[?%d+%]?$") or t:match("^[*†‡§]+$")) then
        return true
    end
    return false
end

local function formatHeaderLabel(link)
    local ref, txt = extractTargetRef(link)
    local t = txt:gsub("^%s+", ""):gsub("%s+$", "")
    if t ~= "" and #t <= 16 then
        if t:match("^%d+$") then
            return string.format(_("Footnote [%s]"), t)
        end
        return string.format(_("Footnote %s"), t)
    end
    local num = ref:match("(%d+)$")
    if num then
        return string.format(_("Footnote [%s]"), num)
    end
    return _("Footnote")
end

local function readXpText(doc, xp)
    if not xp or xp == "" then return "" end
    local txt = ""
    if doc.getTextFromXPointers then
        local ok, res = pcall(function() return doc:getTextFromXPointers(xp, xp) end)
        if ok and type(res) == "string" and res ~= "" then
            txt = res
        end
    end
    if txt == "" and doc.getTextFromXPointer then
        local ok, res = pcall(function() return doc:getTextFromXPointer(xp) end)
        if ok and type(res) == "string" and res ~= "" then
            txt = res
        end
    end
    if txt == "" and doc.getHTMLFromXPointer then
        local ok, res = pcall(function() return doc:getHTMLFromXPointer(xp) end)
        if ok and type(res) == "string" and res ~= "" then
            txt = res:gsub("<[^>]+>", " ")
        end
    end
    return txt:gsub("[%c]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

function FootnotePopup:resolveFootnoteText(link)
    local doc = self.ui and self.ui.document
    if not doc then return "" end
    local ref = extractTargetRef(link)
    local xp = (type(link) == "table" and (link.xpointer or link.target)) or ref
    if not xp or xp == "" then return "" end

    local txt = readXpText(doc, xp)
    -- If XPointer pointed only to the inline <a>/<sup> footnote number (short text),
    -- climb up to the enclosing block (<p>, <li>, <aside>, <div>) up to 3 levels.
    local cur_xp = xp
    for _step = 1, 3 do
        if #txt > 24 then break end
        local parent_xp = cur_xp:match("^(.+)/[^/]+$")
        if not parent_xp or parent_xp:match("/body$") or parent_xp:match("/DocFragment%[%d+%]$") then
            break
        end
        cur_xp = parent_xp
        local ptxt = readXpText(doc, cur_xp)
        if #ptxt > #txt then
            txt = ptxt
        end
    end

    return truncateUtf8Words(txt, MAX_FOOTNOTE_BYTES)
end

function FootnotePopup:init()
    local saved = G_reader_settings and G_reader_settings:readSetting("footnotepopup_enabled")
    self.enabled = (saved ~= false)
    self.hooked_link = nil
    self.orig_onGotoLink = nil
    self.orig_onTap = nil
    self.last_tap_y = nil

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:hookReaderLink()
end

function FootnotePopup:onReaderReady()
    self:hookReaderLink()
end

function FootnotePopup:addToMainMenu(menu_items)
    menu_items.footnote_popup = {
        text_func = function()
            return self.enabled and _("Footnote Popup: ON") or _("Footnote Popup: OFF")
        end,
        sorting_hint = "tools",
        callback = function()
            self.enabled = not self.enabled
            if G_reader_settings then
                G_reader_settings:saveSetting("footnotepopup_enabled", self.enabled)
            end
        end,
    }
end

function FootnotePopup:hookReaderLink()
    local link_mod = self.ui and self.ui.link
    if not link_mod or self.hooked_link == link_mod then return end
    if type(link_mod.onGotoLink) ~= "function" then return end

    self.hooked_link = link_mod
    self.orig_onGotoLink = link_mod.onGotoLink
    local plugin = self

    if type(link_mod.onTap) == "function" then
        self.orig_onTap = link_mod.onTap
        link_mod.onTap = function(lm, arg, ges)
            if ges and ges.pos and ges.pos.y then
                plugin.last_tap_y = ges.pos.y
            end
            return plugin.orig_onTap(lm, arg, ges)
        end
    end

    link_mod.onGotoLink = function(lm, link, neglect_current_location, allow_footnote_popup)
        if not plugin.enabled or not isFootnoteLink(link) then
            return plugin.orig_onGotoLink(lm, link, neglect_current_location, allow_footnote_popup)
        end

        local text = plugin:resolveFootnoteText(link)
        if text == "" then
            return plugin.orig_onGotoLink(lm, link, neglect_current_location, allow_footnote_popup)
        end

        local tap_y = plugin.last_tap_y or math.floor((Device.screen and Device.screen:getHeight() or 800) * 0.4)
        local header = formatHeaderLabel(link)
        plugin:showPopup(header, text, tap_y, function()
            plugin.orig_onGotoLink(lm, link, neglect_current_location, false)
        end)
        return true
    end
end

function FootnotePopup:showPopup(header_title, body_text, tap_y, on_jump)
    local screen = Device.screen
    local sw = screen and screen:getWidth() or 600
    local sh = screen and screen:getHeight() or 800
    local margin = Size.margin.default or 12
    local gap = 22
    local card_w = math.floor(sw * 0.88)
    local inner_w = card_w - (Size.padding.large * 2) - (Size.border.window * 2)

    local modal = InputContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
    }

    local function closePopup()
        UIManager:close(modal)
        modal = nil
        collectgarbage("step", 20)
    end

    local header = TextWidget:new{
        text = header_title,
        face = Font:getFace("smallinfofont", 18),
        fgcolor = Blitbuffer.COLOR_BLACK,
        bold = true,
    }
    local body = TextBoxWidget:new{
        text = body_text,
        face = Font:getFace("cfont", 17),
        width = inner_w,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    local btn_w = math.floor((inner_w - Size.span.horizontal_default) / 2)
    local goto_btn = Button:new{
        text = _("Go to Note"),
        width = btn_w,
        callback = function()
            closePopup()
            if on_jump then on_jump() end
        end,
    }
    local close_btn = Button:new{
        text = _("Close"),
        width = btn_w,
        callback = closePopup,
    }

    local footer = HorizontalGroup:new{
        goto_btn,
        HorizontalSpan:new{ width = Size.span.horizontal_default },
        close_btn,
    }

    local card = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        bordersize = Size.border.window,
        radius = Size.radius.window,
        padding = Size.padding.large,
        VerticalGroup:new{
            align = "left",
            header,
            VerticalSpan:new{ width = Size.span.vertical_default },
            body,
            VerticalSpan:new{ width = Size.span.vertical_default },
            footer,
        },
    }

    local card_sz = card:getSize()
    local card_h = card_sz and card_sz.h or math.floor(sh * 0.35)
    local card_x = math.floor((sw - card_w) / 2)
    local card_y
    if tap_y >= math.floor(sh * 0.65) then
        card_y = math.max(margin, tap_y - card_h - gap)
    else
        card_y = math.min(sh - card_h - margin, tap_y + gap)
    end
    card.dimen = Geom:new{ x = card_x, y = card_y, w = card_w, h = card_h }

    modal[1] = WidgetContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        paintTo = function(self_wc, bb, x, y)
            card:paintTo(bb, card_x, card_y)
        end,
    }

    modal.ges_events = {
        Tap = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = sh },
            },
        },
    }
    function modal:onTap(_arg, ges)
        if ges and ges.pos and card and card.dimen then
            local p, d = ges.pos, card.dimen
            local inside = p.x >= d.x and p.x <= (d.x + d.w)
                       and p.y >= d.y and p.y <= (d.y + d.h)
            if not inside then
                closePopup()
                return true
            end
        end
        return false
    end

    UIManager:show(modal)
end

function FootnotePopup:onCloseDocument()
    if self.hooked_link then
        if self.orig_onGotoLink then self.hooked_link.onGotoLink = self.orig_onGotoLink end
        if self.orig_onTap then self.hooked_link.onTap = self.orig_onTap end
    end
    self.hooked_link = nil
    self.orig_onGotoLink = nil
    self.orig_onTap = nil
    self.last_tap_y = nil
    collectgarbage("step", 20)
end

return FootnotePopup
