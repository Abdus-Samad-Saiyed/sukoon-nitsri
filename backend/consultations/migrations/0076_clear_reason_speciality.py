from django.db import migrations


def clear_reason_speciality(apps, schema_editor):
    Reason = apps.get_model("consultations", "Reason")
    Reason.objects.exclude(speciality__isnull=True).update(speciality=None)


class Migration(migrations.Migration):

    dependencies = [
        ("consultations", "0075_appointment_transcript_posted_lines"),
    ]

    operations = [
        migrations.RunPython(clear_reason_speciality, migrations.RunPython.noop),
    ]
