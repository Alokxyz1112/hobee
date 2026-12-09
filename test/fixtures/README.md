# Test fixtures

Saved pages so the parser tests run offline and never depend on a live mirror.

- `redlib_user_submitted.html`: a Redlib `/user/NAME/submitted?sort=new` page. Markup follows Redlib's
  `post_in_list` template (card layout, HLS off): images, videos, galleries, a link post, a text post,
  a stickied post and the NEXT pagination link.
- `reddit_user_submitted.rss`: Reddit's Atom feed for `/user/NAME/submitted/.rss`, 30 entries with
  i.redd.it images, v.redd.it videos, a gallery and a text post.

Usernames and post ids are placeholders.
