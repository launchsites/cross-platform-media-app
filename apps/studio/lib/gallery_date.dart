String galleryDate(DateTime date, {bool compact = false}) {
  const months = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  const days = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];
  final day = date.day;
  final suffix = day >= 11 && day <= 13
      ? 'th'
      : switch (day % 10) {
          1 => 'st',
          2 => 'nd',
          3 => 'rd',
          _ => 'th',
        };
  final month = months[date.month - 1];
  return compact
      ? '$day$suffix ${month.substring(0, 3)} ${date.year}'
      : '${days[date.weekday - 1]}, $day$suffix $month ${date.year}';
}
