module ApplicationHelper
  def short_date(str)
    Date.parse(str.to_s).strftime("%Y-%m-%d")
  rescue Date::Error
    nil
  end

  def file_icon(kind)
    { "markdown" => "📄", "patch" => "🩹", "text" => "📃" }.fetch(kind, "📦")
  end

  DESIGN_VERDICT_CLASS = { "MECHANISM_DOUBT" => "bad", "SIMPLER_DESIGN_EXISTS" => "warn", "OPEN_QUESTIONS" => "warn" }.freeze

  def design_verdict_badge(verdict)
    cls = DESIGN_VERDICT_CLASS[verdict] or return nil
    tag.span(verdict.tr("_", " ").downcase, class: "verdict verdict-#{cls}")
  end
end
