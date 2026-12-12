CREATE TABLE "schema_migrations" ("version" varchar NOT NULL PRIMARY KEY);
CREATE TABLE "ar_internal_metadata" ("key" varchar NOT NULL PRIMARY KEY, "value" varchar, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL);
CREATE TABLE "review_versions" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "project" varchar NOT NULL, "topic" varchar NOT NULL, "version" integer NOT NULL, "title" varchar, "source_url" varchar, "hackorum_url" varchar, "reviewed_at" datetime(6), "path" varchar NOT NULL, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL, "bug_count" integer, "likely_bug_count" integer, "suspicious_count" integer, "risky_count" integer, "nitpick_count" integer, "typo_count" integer, "post_count" integer, "fyi_count" integer, "withdrawn_count" integer, "cost_usd" float, "total_tokens" integer, "route" varchar, "est_cost_usd" float);
CREATE UNIQUE INDEX "index_review_versions_on_project_and_topic_and_version" ON "review_versions" ("project", "topic", "version") /*application='Webapp'*/;
CREATE INDEX "index_review_versions_on_reviewed_at" ON "review_versions" ("reviewed_at") /*application='Webapp'*/;
CREATE TABLE "documents" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "review_version_id" integer NOT NULL, "relpath" varchar NOT NULL, "kind" varchar NOT NULL, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL, CONSTRAINT "fk_rails_5a393b88fe"
FOREIGN KEY ("review_version_id")
  REFERENCES "review_versions" ("id")
);
CREATE INDEX "index_documents_on_review_version_id" ON "documents" ("review_version_id") /*application='Webapp'*/;
CREATE UNIQUE INDEX "index_documents_on_review_version_id_and_relpath" ON "documents" ("review_version_id", "relpath") /*application='Webapp'*/;
CREATE TABLE "index_states" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "key" varchar NOT NULL, "value" varchar, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL);
CREATE UNIQUE INDEX "index_index_states_on_key" ON "index_states" ("key") /*application='Webapp'*/;
CREATE VIRTUAL TABLE documents_fts USING fts5(content, tokenize = 'porter unicode61')
/* documents_fts(content) */;
CREATE TABLE "agent_credits" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "review_version_id" integer NOT NULL, "agent" varchar NOT NULL, "reported" integer DEFAULT 0 NOT NULL, "unique_count" integer DEFAULT 0 NOT NULL, "post_count" integer DEFAULT 0 NOT NULL, "withdrawn_count" integer DEFAULT 0 NOT NULL, CONSTRAINT "fk_rails_f18ece28c8"
FOREIGN KEY ("review_version_id")
  REFERENCES "review_versions" ("id")
);
CREATE UNIQUE INDEX "index_agent_credits_on_review_version_id_and_agent" ON "agent_credits" ("review_version_id", "agent") /*application='Webapp'*/;
CREATE TABLE "review_people" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "review_version_id" integer NOT NULL, "role" varchar NOT NULL, "name" varchar NOT NULL, "email" varchar, "name_key" varchar NOT NULL, "email_key" varchar, CONSTRAINT "fk_rails_5a4b7c1e2d"
FOREIGN KEY ("review_version_id")
  REFERENCES "review_versions" ("id")
);
CREATE INDEX "index_review_people_on_review_version_id" ON "review_people" ("review_version_id") /*application='Webapp'*/;
INSERT INTO "schema_migrations" (version) VALUES
('20261210120000'),
('20261209120000'),
('20261203120000'),
('20261129120000'),
('20261120120000'),
('20261112120000'),
('20260703124001');

