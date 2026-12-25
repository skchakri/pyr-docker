module ApplicationHelper
  # The drawings are in dashboard/_icons, once per page.
  def icon(name)
    tag.svg(tag.use(href: "#i-#{name}"), class: "icon", "aria-hidden": true)
  end
end
